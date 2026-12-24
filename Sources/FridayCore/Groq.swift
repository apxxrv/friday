import Foundation
import os

struct CleanupConfig: Sendable {
    var model = "openai/gpt-oss-120b"
    /// Tried once if the primary model is gone or rejected; Groq retires models without notice.
    var fallbackModel = "openai/gpt-oss-20b"
    /// Both live paths think briefly: someone is waiting at the cursor. Medium reasoning cost a short
    /// dictation about two seconds at p95 for no visible gain in shape.
    var editReasoning = "low"
    var composeReasoning = "low"
    /// The background term review has no one waiting on it, so it can think as long as it likes.
    var reviewReasoning = "high"
    /// Fixing selected text is asked for on purpose and judged word by word, so accuracy beats speed.
    var fixReasoning = "high"
    static let endpoint = URL(string: "https://api.groq.com/openai/v1/chat/completions")!
    static let models = URL(string: "https://api.groq.com/openai/v1/models")!
    static let timeout: TimeInterval = 5
    /// High reasoning spends 4,000-6,500 tokens thinking, past Groq's default output allowance, and would
    /// run out before any JSON.
    static let review = CallOptions(timeout: 120, maxTokens: 16_000, steersFallback: false)
    static let fix = CallOptions(timeout: 60, maxTokens: 16_000, steersFallback: false)

    /// FRIDAY_CLEANUP_MODEL, FRIDAY_CLEANUP_FALLBACK_MODEL, FRIDAY_COMPOSE_REASONING,
    /// FRIDAY_REVIEW_REASONING and FRIDAY_FIX_REASONING override the defaults.
    init() {
        let env = ProcessInfo.processInfo.environment
        if let m = env["FRIDAY_CLEANUP_MODEL"], !m.isEmpty { model = m }
        if let m = env["FRIDAY_CLEANUP_FALLBACK_MODEL"], !m.isEmpty { fallbackModel = m }
        if let r = env["FRIDAY_COMPOSE_REASONING"], !r.isEmpty { composeReasoning = r }
        if let r = env["FRIDAY_REVIEW_REASONING"], !r.isEmpty { reviewReasoning = r }
        if let r = env["FRIDAY_FIX_REASONING"], !r.isEmpty { fixReasoning = r }
    }
}

struct CallOptions: Sendable {
    var timeout: TimeInterval = CleanupConfig.timeout
    var maxTokens: Int?
    /// Only live cleanup moves later calls onto the fallback model; a background review's trouble must not.
    var steersFallback = true
}

enum CleanupError: Error {
    case http(Int)
    /// The provider no longer serves this model, so every later call would fail the same way.
    case modelGone
    case badResponse
    case timeout
}

/// Groq's OpenAI-compatible chat completions. One URLSession is kept so the connection stays open.
public final class GroqCleanup: CleanupProvider, ComposeProvider, TermReviewProvider {
    private let apiKey: String
    private let config = CleanupConfig()
    private let session: URLSession
    /// Set once the primary model is rejected and the fallback works, so later calls skip the doomed first try.
    private let preferFallback = OSAllocatedUnfairLock(initialState: false)

    public convenience init(apiKey: String) { self.init(apiKey: apiKey, configuration: .default) }

    /// Tests pass a configuration that answers without a network.
    init(apiKey: String, configuration c: URLSessionConfiguration) {
        self.apiKey = apiKey
        c.timeoutIntervalForRequest = CleanupConfig.timeout
        c.httpMaximumConnectionsPerHost = 4
        c.urlCache = nil
        session = URLSession(configuration: c)
    }

    public func prewarm() async { _ = try? await session.data(for: modelsRequest) }

    /// The cheapest authorized call there is.
    private var modelsRequest: URLRequest {
        var request = URLRequest(url: CleanupConfig.models)
        request.timeoutInterval = CleanupConfig.timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    public enum KeyStatus: Sendable { case accepted, rejected, unreachable }

    /// Whether Groq accepts this key.
    public func check() async -> KeyStatus {
        guard let (_, response) = try? await session.data(for: modelsRequest),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .unreachable }
        return switch status {
        case 200 ..< 300: .accepted
        case 401, 403: .rejected
        default: .unreachable
        }
    }

    public func edits(for request: CleanupRequest) async throws -> [CleanupEdit] {
        let content = try await complete(
            system: Self.systemPrompt(wordList: request.wordList), user: Self.userMessage(request),
            reasoning: config.editReasoning)
        guard let payload = try? JSONDecoder().decode(EditsPayload.self, from: Data(content.utf8)) else {
            throw CleanupError.badResponse
        }
        return payload.edits
    }

    public func compose(_ request: CleanupRequest) async throws -> String {
        let content = try await complete(
            system: Self.composePrompt(wordList: request.wordList), user: Self.userMessage(request),
            reasoning: config.composeReasoning)
        guard let payload = try? JSONDecoder().decode(TextPayload.self, from: Data(content.utf8)) else {
            throw CleanupError.badResponse
        }
        return payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text` with its English fixed: spelling, grammar, punctuation and awkward wording.
    public func fix(_ text: String, wordList: [String]) async throws -> String {
        let content = try await complete(
            system: Self.fixPrompt(wordList: wordList), user: "Text to fix:\n" + text,
            reasoning: config.fixReasoning, options: CleanupConfig.fix)
        guard let payload = try? JSONDecoder().decode(TextPayload.self, from: Data(content.utf8)) else {
            throw CleanupError.badResponse
        }
        let fixed = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixed.isEmpty else { throw CleanupError.badResponse }
        return fixed
    }

    public func reviewTerms(
        _ transcripts: [String], wordList: [String], seen: [String]
    ) async throws -> [TermReview.Candidate] {
        let content = try await complete(
            system: TermReview.systemPrompt(wordList: wordList), user: TermReview.userMessage(transcripts, seen: seen),
            reasoning: config.reviewReasoning, options: CleanupConfig.review)
        guard let terms = TermReview.parse(content) else { throw CleanupError.badResponse }
        return terms
    }

    /// The model's reply content, from the primary model or, if that one is gone, the fallback.
    private func complete(
        system: String, user: String, reasoning: String, options: CallOptions = CallOptions()
    ) async throws -> String {
        let fallbackFirst = preferFallback.withLock { $0 }
        let order = fallbackFirst ? [config.fallbackModel, config.model] : [config.model, config.fallbackModel]
        do {
            return try await sendRetryingOnce(system: system, user: user, model: order[0], reasoning: reasoning, options: options)
        } catch let error as CleanupError where Self.tryOtherModel(after: error, options) && config.fallbackModel != config.model {
            let content = try await send(system: system, user: user, model: order[1], reasoning: reasoning, options: options)
            // One bad reply or a rate limit says nothing about the next call; only a retired model does.
            if case .modelGone = error, options.steersFallback {
                preferFallback.withLock { $0 = (order[1] == config.fallbackModel) }
            }
            return content
        }
    }

    /// Groq limits each model separately, so when someone is waiting a rate-limited call moves to the
    /// other model instead of asking the same one again. Background and on-purpose calls keep their model.
    private static func tryOtherModel(after error: CleanupError, _ options: CallOptions) -> Bool {
        switch error {
        case .modelGone, .http(400): true
        case .http(429): options.steersFallback
        default: false
        }
    }

    /// Accuracy beats speed: a rate limit, server error, dropped connection or garbled reply gets
    /// one more try inside the caller's budget instead of falling straight back to raw text.
    private func sendRetryingOnce(
        system: String, user: String, model: String, reasoning: String, options: CallOptions
    ) async throws -> String {
        do {
            return try await send(system: system, user: user, model: model, reasoning: reasoning, options: options)
        } catch let error where Self.isTransient(error, options) && !Task.isCancelled {
            return try await send(system: system, user: user, model: model, reasoning: reasoning, options: options)
        }
    }

    private static func isTransient(_ error: any Error, _ options: CallOptions) -> Bool {
        switch error {
        case CleanupError.http(429): !options.steersFallback
        case CleanupError.http(let code): code >= 500
        case CleanupError.badResponse, is URLError: true
        default: false
        }
    }

    private func send(
        system: String, user: String, model: String, reasoning: String, options: CallOptions
    ) async throws -> String {
        var http = URLRequest(url: CleanupConfig.endpoint)
        http.httpMethod = "POST"
        http.timeoutInterval = options.timeout
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        if model.contains("gpt-oss") { body["reasoning_effort"] = reasoning }
        if let maxTokens = options.maxTokens { body["max_completion_tokens"] = maxTokens }
        http.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: http)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw CleanupError.badResponse }
        guard (200 ..< 300).contains(status) else {
            let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error.code
            let gone = status == 404 || status == 410 || code == "model_decommissioned" || code == "model_not_found"
            throw gone ? CleanupError.modelGone : CleanupError.http(status)
        }
        guard let content = try? JSONDecoder().decode(Reply.self, from: data).choices.first?.message.content else {
            throw CleanupError.badResponse
        }
        return content
    }

    private struct Reply: Decodable {
        struct Choice: Decodable { struct Message: Decodable { var content: String? }; var message: Message }
        var choices: [Choice]
    }

    private struct Failure: Decodable {
        struct Detail: Decodable { var code: String? }
        var error: Detail
    }

    private struct EditsPayload: Decodable { var edits: [CleanupEdit] }
    private struct TextPayload: Decodable { var text: String }
}
