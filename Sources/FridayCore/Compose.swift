import Foundation

/// How the whole-dictation rewrite ended. Everything but adopted, awaited and fresh means the
/// per-sentence edits were inserted instead.
public enum ComposeOutcome: String, Sendable {
    /// Composed during speech for exactly the final text.
    case adopted
    /// Already running for exactly the final text at release.
    case awaited
    /// Started at release.
    case fresh
    /// One segment with no list or self-correction cue: the per-sentence edits were the plan from the start.
    case skipped
    case timeout, failed, rejected
}

public struct ComposeReport: Sendable, Equatable {
    /// Nil when no composer is configured or there was nothing to compose.
    public var outcome: ComposeOutcome?
    public var reason: Faithfulness.Reason?
    /// Compose calls started during this dictation, including stale ones.
    public var calls = 0
    /// Duration of the call that decided the outcome.
    public var callMs: Int?
}

/// Composes the dictation so far while the user is still talking, so release usually finds the
/// finished text waiting. Results are keyed by their exact input text, so one is only ever used
/// for the identical final text. At most one call runs, plus the latest text queued behind it.
actor ComposeAhead {
    private enum Result { case accepted(String), rejected(Faithfulness.Reason), failed }

    /// Groq's free tier allows about 30 requests a minute, shared with the per-sentence edits:
    /// a small change soon after the last call waits for the next segment instead.
    private static let minGap: Duration = .seconds(1)
    private static let bigChangeWords = 5

    private let composer: any ComposeProvider
    private let vocabulary: Vocabulary
    private let context: Task<DictationContext, Never>
    private var parts: [Int: String] = [:]
    private var results: [String: (result: Result, ms: Int)] = [:]
    private var inFlight: (text: String, task: Task<Void, Never>)?
    private var latest: String?
    private var wake: Task<Void, Never>?
    private var lastFinish: (at: ContinuousClock.Instant, words: Int)?
    /// A failed call during speech (often a rate limit) stops further ones until release.
    private var paused = false
    private var released = false
    private var calls = 0

    init(composer: any ComposeProvider, vocabulary: Vocabulary, context: Task<DictationContext, Never>) {
        self.composer = composer
        self.vocabulary = vocabulary
        self.context = context
    }

    /// Segment `index` finished its rules. Composes the text so far once every earlier segment is in
    /// and it is worth a rewrite.
    func ready(index: Int, text: String) {
        parts[index] = text
        var prefix: [String] = []
        while let part = parts[prefix.count] { prefix.append(part) }
        guard index < prefix.count else { return }
        let joined = TextShape.join(prefix, vocabulary: vocabulary)
        guard Self.worthComposing(segments: prefix.count { !$0.isEmpty }, text: joined) else { return }
        offer(joined)
    }

    /// A single segment without a list or self-correction cue has no sentence shape for a rewrite to
    /// fix, and waiting at release for a fresh rewrite is what made short dictations slow.
    static func worthComposing(segments: Int, text: String) -> Bool {
        segments > 1 || hasCue(text)
    }

    private static let wordCues: Set<String> = ["first", "second", "third", "then", "also", "next", "wait", "actually", "sorry"]
    /// Only with punctuation after them: "one, fix the bug", "no, Wednesday", "No no no."
    private static let commaCues: Set<String> = ["one", "two", "1", "2", "no"]
    private static let countedItems: Set<String> = ["one", "two", "three", "1", "2", "3"]

    static func hasCue(_ text: String) -> Bool {
        let tokens = text.lowercased().replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace)
        let words = tokens.map { $0.filter { $0.isLetter || $0.isNumber || $0 == "'" } }
        for (i, word) in words.enumerated() {
            let next = i + 1 < words.count ? words[i + 1] : ""
            if wordCues.contains(word) || (word == "i" && next == "mean") || (word == "number" && countedItems.contains(next)) {
                return true
            }
            if tokens[i].last.map({ ",.!?".contains($0) }) == true, commaCues.contains(word) { return true }
            // A word said twice in a row is a restart ("rewrite, rewrite", "no no"), which only a rewrite removes.
            if word.count > 1, word == next { return true }
        }
        return false
    }

    private func offer(_ text: String) {
        guard !released, !paused, !text.isEmpty, results[text] == nil, inFlight?.text != text else { return }
        if inFlight != nil { latest = text; return }
        if let last = lastFinish, ContinuousClock.now - last.at < Self.minGap,
           Self.words(text) - last.words < Self.bigChangeWords {
            latest = text
            if wake == nil {
                wake = Task { [weak self] in
                    try? await Task.sleep(until: last.at + Self.minGap)
                    await self?.drain()
                }
            }
            return
        }
        start(text)
    }

    private func drain() {
        wake = nil
        guard inFlight == nil, let next = latest else { return }
        latest = nil
        offer(next)
    }

    private func start(_ text: String) {
        calls += 1
        let composer = composer, wordList = vocabulary.terms, context = context
        let started = ContinuousClock.now
        inFlight = (text, Task {
            let c = await context.value
            let request = CleanupRequest(text: text, wordList: wordList, hints: c.vocabulary.hints(in: text), screen: c.screen)
            let result: Result
            do {
                let out = try await composer.compose(request)
                result = Faithfulness.rejection(input: text, output: out, vocabulary: c.vocabulary).map(Result.rejected)
                    ?? .accepted(out)
            } catch {
                result = .failed
            }
            self.finished(text, result, ms: (ContinuousClock.now - started).ms)
        })
    }

    private func finished(_ text: String, _ result: Result, ms: Int) {
        results[text] = (result, ms)
        if inFlight?.text == text { inFlight = nil }
        lastFinish = (ContinuousClock.now, Self.words(text))
        if case .failed = result { paused = true }
        if let next = latest { latest = nil; offer(next) }
    }

    /// The composed final text, or nil with the reason the per-sentence edits should be used.
    /// Waits no later than `deadline`.
    func final(_ text: String, deadline: ContinuousClock.Instant) async -> (text: String?, report: ComposeReport) {
        released = true
        paused = false
        latest = nil
        wake?.cancel()
        var outcome = ComposeOutcome.adopted
        if !isSettled(text) {
            if let running = inFlight, running.text == text {
                outcome = .awaited
                await wait(for: running.task, until: deadline)
            } else {
                // A failed call is worth one more try; a stale one only costs rate.
                results[text] = nil
                inFlight?.task.cancel()
                inFlight = nil
                outcome = .fresh
                start(text)
                if let running = inFlight { await wait(for: running.task, until: deadline) }
            }
        }
        var report = ComposeReport(outcome: outcome, calls: calls, callMs: results[text]?.ms)
        switch results[text]?.result {
        case let .accepted(out)?:
            return (out, report)
        case let .rejected(reason)?:
            report.outcome = .rejected
            report.reason = reason
        case .failed?:
            report.outcome = .failed
        case nil:
            report.outcome = .timeout
            inFlight?.task.cancel()
        }
        return (nil, report)
    }

    /// Accepted or rejected: asking again would not change the answer.
    private func isSettled(_ text: String) -> Bool {
        switch results[text]?.result {
        case .accepted?, .rejected?: true
        case .failed?, nil: false
        }
    }

    private func wait(for task: Task<Void, Never>, until deadline: ContinuousClock.Instant) async {
        _ = try? await race({ await task.value }) {
            try await Task.sleep(until: deadline)
            throw CleanupError.timeout
        }
    }

    /// The dictation was not worth composing; anything still running is stopped.
    func skip() -> ComposeReport {
        close()
        return ComposeReport(outcome: .skipped, calls: calls)
    }

    /// Stops anything still running once the dictation is over.
    func close() {
        wake?.cancel()
        inFlight?.task.cancel()
        latest = nil
        released = true
    }

    private static func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }
}
