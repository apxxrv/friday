import Foundation
import FridayCore

private let script = [1: "Hello there.", 2: "This is the second part.", 3: "And a third."]

/// 1.0 s speech, 0.8 s pause, repeated; the last part has no trailing silence unless asked.
private func clip(_ ids: [Float], trailingSilence: Double = 0) -> [Float] {
    var parts: [(Float, Double)] = [(0, 0.3)]
    for (i, id) in ids.enumerated() {
        parts.append((id, 1.0))
        if i < ids.count - 1 { parts.append((0, 0.8)) }
    }
    if trailingSilence > 0 { parts.append((0, trailingSilence)) }
    return audio(parts)
}

private func session(
    _ transcriber: ScriptedTranscriber, _ inserter: RecordingInserter,
    cleanup: (any CleanupProvider)? = nil, timeout: Duration = .seconds(2)
) -> DictationSession {
    DictationSession(
        transcriber: transcriber, detector: LevelDetector(), cleanup: cleanup, inserter: inserter,
        vocabulary: ["Supabase"], cleanupTimeout: timeout
    )
}

private func runClip(_ t: any Transcriber, _ samples: [Float]) async -> DictationResult {
    await DictationSession(transcriber: t, detector: LevelDetector(), cleanup: nil, inserter: RecordingInserter())
        .run(audio: stream(samples))
}

func sessionTests() async {
    // Pipeline order: a closed segment is transcribed while the user is still talking, cleanup
    // follows its transcript, and the single insert is last.
    do {
        let trace = Trace()
        let inserter = RecordingInserter(trace: trace)
        let cleanup = FakeCleanup { req in await trace.add("cleanup:" + req.text); return [] }
        let s = session(ScriptedTranscriber(words: script, trace: trace), inserter, cleanup: cleanup)
        let first = clip([0.1], trailingSilence: 0.8)
        let rest = clip([0.2])
        let live = AsyncStream<[Float]> { c in
            Task {
                c.yield(first)
                for _ in 0 ..< 200 {
                    if await trace.events.contains("cleanup:Hello there.") { break }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                await trace.add("second part spoken")
                c.yield(rest); c.finish()
            }
        }
        let result = await s.run(audio: live)
        let events = await trace.events
        await check(events, ["transcribe:1", "cleanup:Hello there.", "second part spoken", "transcribe:2",
                             "cleanup:This is the second part.", "insert"], "pipeline order")
        await check(result.text, "Hello there. This is the second part.", "pipeline text")
        await check(await inserter.inserted.count, 1, "exactly one insert")
    }

    // A filler-only segment adds nothing, and a pause mid-sentence does not start a new one.
    do {
        let words = [1: "to sort of", 2: "Um.", 3: "You know like mute it."]
        let inserter = RecordingInserter()
        let r = await session(ScriptedTranscriber(words: words, trace: Trace()), inserter).run(audio: stream(clip([0.1, 0.2, 0.3])))
        await check(r.segments, 3, "three segments")
        await check(await inserter.inserted, ["to sort of you know like mute it."], "filler segment dropped, sentence continues")
        let alone = RecordingInserter()
        let r2 = await session(ScriptedTranscriber(words: [1: "Um.", 2: "You know like mute it."], trace: Trace()), alone)
            .run(audio: stream(clip([0.1, 0.2])))
        await check(r2.text, "You know like mute it.", "filler first: next segment starts the text")
        let none = RecordingInserter()
        let r3 = await session(ScriptedTranscriber(words: [1: "Um.", 2: "uh"], trace: Trace()), none)
            .run(audio: stream(clip([0.1, 0.2])))
        let insertedNone = await none.inserted
        await check(r3.outcome == nil && insertedNone.isEmpty, "fillers only: nothing inserted")
    }

    // A segment that fails once is retried on its own; the whole clip is never transcribed.
    do {
        let inserter = RecordingInserter()
        let trace = Trace()
        let t = ScriptedTranscriber(words: script, trace: trace, failFirst: [2])
        let r = await session(t, inserter).run(audio: stream(clip([0.1, 0.2, 0.3])))
        await check(r.text, "Hello there. This is the second part. And a third.", "no text lost after segment failure")
        await check(await trace.events.filter { $0.contains("+") }.count, 0, "whole clip is never transcribed")
        await check(await trace.events.filter { $0 == "transcribe:2" }.count, 2, "failed segment transcribed twice")
        await check(await inserter.inserted.count, 1, "single insert after failure")
    }

    // A segment that fails twice is dropped; the others survive and the failure is reported.
    do {
        let inserter = RecordingInserter()
        let trace = Trace()
        let t = ScriptedTranscriber(words: script, trace: trace, failOn: [2])
        let r = await session(t, inserter).run(audio: stream(clip([0.1, 0.2, 0.3])))
        await check(r.text, "Hello there. And a third.", "surviving segments still inserted")
        await check(await trace.events.filter { $0 == "transcribe:2" }.count, 2, "exactly one retry")
        await check(await inserter.inserted, ["Hello there. And a third."], "inserted once with surviving text")
    }

    // A failed segment is retried however short it is (speech just over the 250 ms minimum).
    do {
        let trace = Trace()
        let t = ScriptedTranscriber(words: script, trace: trace, failFirst: [1])
        let short = audio([(0, 0.3), (0.1, 0.29), (0, 0.3)])
        let r = await session(t, RecordingInserter()).run(audio: stream(short))
        await check(r.text, "Hello there.", "short failed segment is recovered")
    }

    // A retry with fewer words is discarded; an empty first result takes any retry.
    do {
        let t = SequencedTranscriber(replies: ["one two three", "one"])
        let r = await runClip(t, clip([0.1]))
        await check(r.text, "one two three", "retry with fewer words is discarded")
        let t2 = SequencedTranscriber(replies: ["", "hello"])
        let r2 = await runClip(t2, clip([0.1]))
        await check(r2.text, "hello", "empty first result takes the retry")
    }

    // A transcriber that hangs fails its segment after the transcribe timeout instead of hanging the session.
    do {
        let s = DictationSession(
            transcriber: HangingTranscriber(), detector: LevelDetector(), cleanup: nil, inserter: RecordingInserter(),
            transcribeTimeout: .milliseconds(100)
        )
        let started = ContinuousClock.now
        let r = await s.run(audio: stream(clip([0.1])))
        await check(r.outcome == nil, "hung transcription inserts nothing")
        await check(ContinuousClock.now - started < .seconds(2), "hung transcriber does not hang the session")
    }

    // markReleased starts the clock and the cleanup budget, not the end of the stream.
    do {
        let inserter = RecordingInserter()
        let slow = FakeCleanup { _ in await stubborn(5); return [] }
        let s = session(ScriptedTranscriber(words: script, trace: Trace()), inserter, cleanup: slow, timeout: .milliseconds(300))
        let samples = clip([0.1, 0.2])
        let live = AsyncStream<[Float]> { c in
            Task {
                c.yield(samples)
                try? await Task.sleep(for: .milliseconds(100))
                await s.markReleased()
                try? await Task.sleep(for: .milliseconds(700))
                c.finish()
            }
        }
        let started = ContinuousClock.now
        let r = await s.run(audio: live)
        await check(r.text, "Hello there. This is the second part.", "expired budget keeps rule-processed text")
        await check(r.releaseToInsertMs >= 700 && r.releaseToInsertMs < 900, "release clock starts at markReleased")
        await check(ContinuousClock.now - started < .seconds(3), "stubborn cleanup does not delay the insert")
    }

    // Cleanup that errors, or returns edits that do not apply or rewrite too much, leaves the raw text.
    for (name, cleanup) in [
        ("error", FakeCleanup { _ in throw Boom() }),
        ("missing find", FakeCleanup { _ in [CleanupEdit(find: "nonexistent words", replace: "x")] }),
        ("rewrite", FakeCleanup { _ in [CleanupEdit(find: "Hello there.", replace: "Greetings, my dearest friend, welcome")] }),
    ] {
        let inserter = RecordingInserter()
        let r = await session(ScriptedTranscriber(words: script, trace: Trace()), inserter, cleanup: cleanup)
            .run(audio: stream(clip([0.1])))
        await check(r.text, "Hello there.", "bad cleanup (\(name)) keeps raw text")
        await check(await inserter.inserted.count, 1, "one insert with bad cleanup (\(name))")
    }

    // Silence inserts nothing.
    do {
        let inserter = RecordingInserter()
        let r = await session(ScriptedTranscriber(words: script, trace: Trace()), inserter).run(audio: stream(audio([(0, 1.0)])))
        await check(r.outcome == nil && r.text.isEmpty, "silence inserts nothing")
        await check(await inserter.inserted.count, 0, "no insert call for silence")
    }

    // Safety net: tokens cover only a sliver of the utterance, so that one segment is transcribed again.
    do {
        let t = SequencedTranscriber(replies: ["partial", "partial words here"])
        let r = await runClip(t, clip([0.1]))
        await check(r.text, "partial words here", "uncovered speech over 300 ms: the longer retry replaces the first result")
        await check(await t.calls.count, 2, "one retry only")
    }

    // Speculation: a pause before release starts the tail's job early, and release adopts it.
    let pausedTail = audio([(0, 0.3), (0.1, 1.0), (0, 0.3)])
    do {
        let words = [1: "I use superbase today."]
        let good = FakeCleanup { _ in [CleanupEdit(find: "superbase", replace: "Supabase")] }
        let trace = Trace(), inserter = RecordingInserter()
        _ = await session(ScriptedTranscriber(words: words, trace: trace), inserter, cleanup: good).run(audio: stream(pausedTail))
        let plain = await session(ScriptedTranscriber(words: words, trace: Trace()), RecordingInserter(), cleanup: good)
            .run(audio: stream(audio([(0, 0.3), (0.1, 1.0)])))
        await check(await inserter.inserted, [plain.text], "speculative tail inserts the same text once")
        await check(await trace.events, ["transcribe:1"], "speculative tail is transcribed once")
    }

    // Speech resumes after a short pause: the speculative job is discarded and every word appears once.
    do {
        let trace = Trace(), inserter = RecordingInserter()
        let s = session(ScriptedTranscriber(words: script, trace: trace), inserter)
        let live = AsyncStream<[Float]> { c in
            Task {
                c.yield(pausedTail)
                for _ in 0 ..< 200 where !(await trace.events.contains("transcribe:1")) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                c.yield(audio([(0.2, 1.0)])); c.finish()
            }
        }
        _ = await s.run(audio: live)
        await check(await trace.events, ["transcribe:1", "transcribe:1+2"], "speculation ran, then the full segment")
        await check(await inserter.inserted, ["Hello there. This is the second part."], "discarded speculation adds nothing")
    }

    // Speculative cleanup still running at release is awaited within the shared budget, not restarted.
    do {
        let trace = Trace(), calls = Calls()
        let slow = FakeCleanup { _ in
            _ = await calls.next(); await trace.add("cleanup")
            try await Task.sleep(for: .milliseconds(300))
            return [CleanupEdit(find: "superbase", replace: "Supabase")]
        }
        let s = session(ScriptedTranscriber(words: [1: "I use superbase today."], trace: Trace()), RecordingInserter(), cleanup: slow)
        let live = AsyncStream<[Float]> { c in
            Task {
                c.yield(pausedTail)
                for _ in 0 ..< 200 where !(await trace.events.contains("cleanup")) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                try? await Task.sleep(for: .milliseconds(100))
                await s.markReleased(); c.finish()
            }
        }
        let r = await s.run(audio: live)
        await check(r.text, "I use Supabase today.", "in-flight speculative cleanup is used")
        await check(await calls.count, 1, "speculative cleanup is not restarted")
        await check(r.releaseToInsertMs < 290, "release waits only for the rest of the cleanup")
    }

    // A speculative transcription that throws is retried like any segment; no text is lost.
    do {
        let trace = Trace(), inserter = RecordingInserter()
        let t = ScriptedTranscriber(words: script, trace: trace, failFirst: [1])
        _ = await session(t, inserter).run(audio: stream(pausedTail))
        await check(await inserter.inserted, ["Hello there."], "failed speculative transcription keeps the text")
        await check(await trace.events.filter { $0 == "transcribe:1" }.count, 2, "one retry after a failed speculation")
    }
}
