import Foundation
import Synchronization
@testable import FridayCore

/// Accidental repeats go; deliberate ones, names and numbers stay.
func stutterTests() async {
    let cases = [
        ("I want to I want to thank you.", "I want to thank you."),
        ("We we should ship the the app.", "We should ship the app."),
        ("is gonna bring is gonna bring three", "is gonna bring three"),
        ("we would paint this we would paint this.", "we would paint this."),
        ("rather than showing her Showing her the garden.", "rather than showing her the garden."),
        ("So how do you fold how do you fold it?", "So how do you fold it?"),
        ("I think that that is fine.", "I think that that is fine."),
        ("I told you you should go.", "I told you you should go."),
        ("Log in in the morning.", "Log in in the morning."),
        ("It is very very good.", "It is very very good."),
        ("Do this, do this now.", "Do this, do this now."),
        ("No no no no.", "No no no no."),
        ("one two one two", "one two one two"),
        ("If you can you can come.", "If you can you can come."),
        ("Whatever you do you do well.", "Whatever you do you do well."),
    ]
    for (input, expected) in cases { await check(TextShape.removeStutters(input), expected, "stutter: \(input)") }
    await check(TextShape.removeStutters(TextShape.removeFillers("I um I think so.")), "I think so.", "a repeat around an um")

    let text = "I use superbase with the parakeet model."
    let good = CleanupEdit(find: "superbase", replace: "Supabase")
    await check(EditApplier.apply([CleanupEdit(find: "not there", replace: "x"), good], to: text),
                "I use Supabase with the parakeet model.", "one bad edit does not cost the good ones")
}

/// Answers each request by model name, without a network.
private final class StubProvider: URLProtocol, @unchecked Sendable {
    static let replies = Mutex<[String: (status: Int, body: String)]>([:])
    static let asked = Mutex<[String]>([])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(contentsOf: buffer[..<n]) }
            stream.close()
        }
        let model = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["model"] as? String ?? ""
        Self.asked.withLock { $0.append(model) }
        let reply = Self.replies.withLock { $0[model] } ?? (status: 500, body: "")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Only a retired model moves later calls to the fallback; one bad reply or a rate limit must not.
func failoverTests() async {
    let ok = (status: 200, body: #"{"choices":[{"message":{"content":"{\"edits\":[]}"}}]}"#)
    let primary = CleanupConfig().model, fallback = CleanupConfig().fallbackModel
    let cases: [(String, (status: Int, body: String), second: String)] = [
        ("rate limit", (429, ""), primary),
        ("garbled JSON", (400, #"{"error":{"code":"json_validate_failed"}}"#), primary),
        ("retired model", (400, #"{"error":{"code":"model_decommissioned"}}"#), fallback),
        ("missing model", (404, #"{"error":{"code":"model_not_found"}}"#), fallback),
    ]
    for (name, failure, second) in cases {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProvider.self]
        let groq = GroqCleanup(apiKey: "test", configuration: configuration)
        StubProvider.asked.withLock { $0 = [] }
        StubProvider.replies.withLock { $0 = [primary: failure, fallback: ok] }
        let request = CleanupRequest(text: "hello", wordList: [], hints: [])
        await check((try? await groq.edits(for: request)) != nil, "\(name): the fallback model answers")
        _ = try? await groq.edits(for: request)
        let asked = StubProvider.asked.withLock { $0 }
        await check(Array(asked.prefix(3)), [primary, fallback, second], "\(name): who is asked first next time")
    }
}

/// Letting go mid-word waits for the word, never past the limit, and not at all in silence.
func wordEndTests() async {
    func wait(_ parts: [(Float, Double)], then more: [(Float, Double)]) async -> Duration {
        let s = DictationSession(
            transcriber: ScriptedTranscriber(words: [1: "Hello there."], trace: Trace()), detector: LevelDetector(),
            cleanup: nil, inserter: RecordingInserter())
        let (live, sink) = AsyncStream<[Float]>.makeStream()
        let run = Task { await s.run(audio: live) }
        sink.yield(audio(parts))
        try? await Task.sleep(for: .milliseconds(150))
        // Only the wait is timed, so a slow machine's pauses elsewhere do not count.
        async let waited = {
            let started = ContinuousClock.now
            await s.waitForWordEnd()
            return ContinuousClock.now - started
        }()
        try? await Task.sleep(for: .milliseconds(40))
        sink.yield(audio(more))
        let took = await waited
        sink.finish()
        _ = await run.value
        return took
    }
    let silent = await wait([(0.1, 0.5), (0, 0.2)], then: [])
    await check(silent < .milliseconds(100), "silence at key-up adds no wait")
    let word = await wait([(0.1, 0.512)], then: [(0, 0.1)])
    await check(word >= .milliseconds(30) && word < .milliseconds(190), "mid-word key-up waits for the word to end")
    let endless = await wait([(0.1, 0.512)], then: [(0.1, 0.1)])
    await check(endless >= .milliseconds(190) && endless < .milliseconds(400), "the wait is capped")
}

/// The guard runs after key-up, so a long dictation must not make it slow.
func alignmentTests() async {
    let words = (0 ..< 400).map { "word\($0 % 180)x" }
    let input = words.joined(separator: " ")
    let started = ContinuousClock.now
    await check(Faithfulness.rejection(input: input, output: input, vocabulary: Vocabulary(terms: [])), nil, "an unchanged long text passes")
    await check(ContinuousClock.now - started < .seconds(3), "a 400-word check stays fast even in a debug build")
}
