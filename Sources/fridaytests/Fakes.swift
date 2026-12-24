import Foundation
import FridayCore

let rate = Audio.sampleRate

/// Tone parts: amplitude 0 is silence, anything else is "speech" whose value identifies the utterance.
func audio(_ parts: [(Float, Double)]) -> [Float] {
    parts.flatMap { [Float](repeating: $0.0, count: Int($0.1 * Double(rate))) }
}

func stream(_ samples: [Float], chunk: Int = 1600) -> AsyncStream<[Float]> {
    AsyncStream { c in
        var i = 0
        while i < samples.count { c.yield(Array(samples[i ..< min(i + chunk, samples.count)])); i += chunk }
        c.finish()
    }
}

struct LevelDetector: SpeechDetector {
    var frameSamples: Int { 512 }
    func speechProbability(_ frame: [Float]) async throws -> Float { frame.contains { abs($0) > 0.01 } ? 1 : 0 }
    func reset() async {}
}

actor Trace {
    private(set) var events: [String] = []
    func add(_ e: String) { events.append(e) }
}

struct Boom: Error {}

/// Reads utterance ids (amplitudes) out of the samples, so tests can script text per segment.
struct ScriptedTranscriber: Transcriber {
    var words: [Int: String]
    var trace: Trace
    var failOn: Set<Int> = []
    /// Utterances whose first transcription throws and whose retry works.
    var failFirst: Set<Int> = []

    func transcribe(_ samples: [Float]) async throws -> Transcript {
        var ids: [Int] = []
        var spans: [Int: (Int, Int)] = [:]
        for (i, s) in samples.enumerated() where abs(s) > 0.01 {
            let id = Int((abs(s) * 10).rounded())
            if let span = spans[id] { spans[id] = (span.0, i) } else { ids.append(id); spans[id] = (i, i) }
        }
        let event = "transcribe:" + ids.map(String.init).joined(separator: "+")
        let earlier = await trace.events.filter { $0 == event }.count
        await trace.add(event)
        if ids.count == 1, failOn.contains(ids[0]) || (failFirst.contains(ids[0]) && earlier == 0) { throw Boom() }
        let tokens = ids.map { id -> Token in
            let (a, b) = spans[id]!
            return Token(text: words[id] ?? "", start: Double(a) / Double(rate), end: Double(b + 1) / Double(rate))
        }
        return Transcript(text: ids.compactMap { words[$0] }.joined(separator: " "), tokens: tokens)
    }
}

actor RecordingInserter: TextInserter {
    private(set) var inserted: [String] = []
    let trace: Trace?
    init(trace: Trace? = nil) { self.trace = trace }
    func captureTarget() async -> Bool { true }
    func insert(_ text: String) async -> InsertOutcome {
        inserted.append(text)
        await trace?.add("insert")
        return .inserted
    }
}

struct FakeCleanup: CleanupProvider {
    var handler: @Sendable (CleanupRequest) async throws -> [CleanupEdit]
    func edits(for request: CleanupRequest) async throws -> [CleanupEdit] { try await handler(request) }
    func prewarm() async {}
}

/// Ignores cancellation, like a provider stuck in a blocking call.
func stubborn(_ seconds: Double) async {
    await Task { try? await Task.sleep(for: .seconds(seconds)) }.value
}

actor Calls {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}

/// Scripted replies in call order; tokens cover only a sliver so every reply looks incomplete.
struct SequencedTranscriber: Transcriber {
    var replies: [String]
    var calls = Calls()
    func transcribe(_ samples: [Float]) async throws -> Transcript {
        let n = await calls.next()
        let text = replies[min(n, replies.count) - 1]
        return Transcript(text: text, tokens: [Token(text: text, start: 0.15, end: 0.25)])
    }
}

struct HangingTranscriber: Transcriber {
    func transcribe(_ samples: [Float]) async throws -> Transcript {
        await stubborn(5)
        return Transcript(text: "late", tokens: [])
    }
}

struct FakeCompose: ComposeProvider {
    var handler: @Sendable (CleanupRequest) async throws -> String
    func compose(_ request: CleanupRequest) async throws -> String { try await handler(request) }
}
