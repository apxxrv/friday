import Foundation
@testable import FridayCore

/// The faithfulness guard, on the kinds of sentence people really dictate: rewrites that only fix shape pass,
/// anything that swaps, drops or invents meaning is rejected.
func faithfulnessTests() async {
    let vocab = Vocabulary(terms: ["Postgres", "claude", "Supabase", "TestFlight"])
    func verdict(_ input: String, _ output: String) -> Faithfulness.Reason? {
        Faithfulness.rejection(input: input, output: output, vocabulary: vocab)
    }
    let accepted: [(String, String, String)] = [
        ("Pack. As much as I can. Old books that we own, old maps that we own from the trip. So that the code base gets lighter. And the hallway gets wider. Without losing anything.",
         "Pack, as much as I can, old books that we own, old maps that we own from the trip, so that the codebase gets lighter and the hallway gets wider, without losing anything.",
         "choppy periods merged"),
        ("We sold three four thousand tickets and refunded. eighteen. Everyone still came.",
         "We sold three or four thousand tickets and refunded eighteen. Everyone still came.", "fragment joined, numbers kept"),
        ("So can I like let her a card about it?", "Can I send her a card about it?", "fillers dropped, misheard word fixed"),
        ("I asked Claudia to fix the tests.", "I asked claude to fix the tests.", "word-list term the matcher proposed"),
        ("Let's meet on Tuesday, wait, Wednesday at noon.", "Let's meet on Wednesday at noon.", "self-correction"),
        ("We should we should ship it today.", "We should ship it today.", "repeat dropped"),
        ("Your answer should be shorter in the sense in the context of what she asked.",
         "Your answer should be shorter in the context of what she asked.", "restart dropped"),
        ("I'm gonna push it to TestFlight.", "I'm going to push it to TestFlight.", "gonna"),
        ("And Another thing should be clean up.", "And another thing should be cleaned up.", "stray capital and grammar"),
        ("Today I need to fix the login bug, then update the docs, and also call the bank.",
         "Today I need to:\n1. Fix the login bug\n2. Update the docs\n3. Call the bank", "numbered list from the speaker's words"),
        ("First, fix the login bug. Second, update the docs.", "1. Fix the login bug.\n2. Update the docs.", "spoken ordinals become list numbers"),
        ("Repaint, repaint. No no no no. The dog's repaint is finished in the back room.",
         "The docks repaint is finished in the back room.", "false start cancelled with no no no"),
    ]
    for (input, output, name) in accepted {
        await check(verdict(input, output), nil, "guard accepts: \(name)")
    }
    let rejected: [(String, String, Faithfulness.Reason, String)] = [
        ("In pointers obviously.", "In Postgres obviously.", .term, "word-list term with no sound match"),
        ("And Another thing should be", "And another should be", .deletion, "content word deleted"),
        ("I'll send the report tomorrow.", "I'll send the report tomorrow. Let me know if you have any questions.", .insertion, "invented sentence"),
        ("It costs $2,400 a month.", "It costs $2,500 a month.", .number, "number changed"),
        ("Do not merge it yet.", "Do merge it yet.", .negation, "negation dropped"),
        ("So basically what I want is for the app to start faster when you open it in the morning.",
         "I want the app to launch faster.", .deletion, "summary"),
        ("Fix the login bug.", "**Fix** the login bug.", .markup, "markdown"),
        ("Fix the login bug then update the docs.", "Here are your tasks:\n1. Fix the login bug\n2. Update the docs", .insertion,
         "invented list lead-in"),
        ("What time is the meeting?", "The meeting is at 3.", .number, "answering the question"),
        ("Add a sticker. Or like a photo of Saturn or like a sketch of Saturn.",
         "Add a sticker, a photo of Saturn, a sketch of Saturn.", .deletion, "dropped alternatives"),
    ]
    for (input, output, reason, name) in rejected {
        await check(verdict(input, output), reason, "guard rejects: \(name)")
    }
}

func correctionTests() async {
    let inserted = " I asked Claudia to fix it."
    func learned(_ now: String, after: String = "") -> String? {
        Corrections.learned(inserted: inserted, before: "Notes from today:", after: after, now: now)
    }
    await check(learned("Notes from today: I asked Claude to fix it."), "Claude", "a replaced word is learned")
    await check(learned("Notes from today: I asked Claude to fix it. Then I kept typing"), "Claude",
                "text typed after the insert does not hide the fix")
    await check(learned("Notes from today: I asked Claudia to fix it."), nil, "an untouched insert teaches nothing")
    await check(learned("Notes from today: Claude will handle the fix tomorrow morning."), nil, "a rewritten sentence teaches nothing")
    await check(learned("Notes from today: I asked her to fix it."), nil, "a common word is not learned")
    await check(learned("Something else entirely."), nil, "an insert that cannot be found teaches nothing")
}

private func clip(_ ids: [Float], trailingSilence: Double = 0) -> [Float] {
    var parts: [(Float, Double)] = [(0, 0.3)]
    for (i, id) in ids.enumerated() {
        parts.append((id, 1.0))
        if i < ids.count - 1 { parts.append((0, 0.8)) }
    }
    if trailingSilence > 0 { parts.append((0, trailingSilence)) }
    return audio(parts)
}

func composeSessionTests() async {
    let words = [1: "So I asked Claudia.", 2: "To fix the tests."]
    let composed = "So I asked claude to fix the tests."
    func session(_ composer: FakeCompose, _ inserter: RecordingInserter, timeout: Duration = .seconds(2)) -> DictationSession {
        DictationSession(
            transcriber: ScriptedTranscriber(words: words, trace: Trace()), detector: LevelDetector(), cleanup: nil,
            composer: composer, inserter: inserter, vocabulary: ["claude"], cleanupTimeout: timeout)
    }
    let good = FakeCompose { req in req.text == "So I asked Claudia. To fix the tests." ? composed : req.text }

    // Composed while the user is still talking: release adopts the result and inserts it once.
    do {
        let calls = Trace(), inserter = RecordingInserter()
        let s = session(FakeCompose { req in await calls.add(req.text); return try await good.handler(req) }, inserter)
        let live = AsyncStream<[Float]> { c in
            Task {
                c.yield(clip([0.1, 0.2], trailingSilence: 0.8))
                for _ in 0 ..< 300 where !(await calls.events.contains("So I asked Claudia. To fix the tests.")) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                try? await Task.sleep(for: .milliseconds(50))
                c.finish()
            }
        }
        let r = await s.run(audio: live)
        await check(r.compose.outcome, .adopted, "compose during speech is adopted at release")
        await check(await inserter.inserted, [composed], "adopted compose inserted once")
        await check(r.releaseToInsertMs < 100, "adopted compose adds no wait after release")
    }

    // Nothing composed ahead for the final text: one fresh call at release.
    do {
        let inserter = RecordingInserter()
        let r = await session(good, inserter).run(audio: stream(clip([0.1, 0.2])))
        await check([ComposeOutcome.fresh, .awaited].contains(r.compose.outcome ?? .failed), "final text composed at release")
        await check(await inserter.inserted, [composed], "fresh compose inserted once")
    }

    // A rewrite the guard rejects, a failing call and a call past the budget all fall back to the
    // per-sentence text.
    let fallbacks: [(String, FakeCompose, ComposeOutcome)] = [
        ("rejected", FakeCompose { _ in "So I asked claude to fix the tests and deploy it." }, .rejected),
        ("failed", FakeCompose { _ in throw Boom() }, .failed),
        ("timeout", FakeCompose { _ in await stubborn(5); return composed }, .timeout),
    ]
    for (name, composer, expected) in fallbacks {
        let inserter = RecordingInserter()
        let started = ContinuousClock.now
        let r = await session(composer, inserter, timeout: .milliseconds(300)).run(audio: stream(clip([0.1, 0.2])))
        await check(r.compose.outcome, expected, "compose \(name) is reported")
        await check(await inserter.inserted, ["So I asked Claudia. To fix the tests."], "compose \(name) falls back to per-sentence text")
        await check(ContinuousClock.now - started < .seconds(2), "compose \(name) stays inside the budget")
    }
}

/// The term review's own checks: a model suggestion joins the word list only when the reviewed
/// transcripts back it up.
func termReviewTests() async {
    typealias C = TermReview.Candidate
    func verdict(
        _ heard: String, _ right: String, in texts: [String], known: [String] = [], seen: [String] = ["Wispr Flow"]
    ) -> TermReview.Rejection? {
        TermReview.judge([C(heard: heard, right: right)], transcripts: texts, wordList: known, seen: seen).first?.rejection
    }
    let twice = ["I switched to Whisper Foo today.", "whisper foo is fast, and pointers are hard.", "In pointers obviously."]
    await check(verdict("Whisper Foo", "Wispr Flow", in: twice), nil, "a mishearing seen twice is learned")
    await check(verdict("Whisper Foo", "Wispr Flow", in: [twice[0]]), .rare, "a mishearing seen once is not")
    await check(verdict("Whisper Fo", "Wispr Flow", in: twice), .rare, "heard must match whole words")
    await check(verdict("pointers", "Postgres", in: twice), .notClose, "a term that does not sound like the heard words is refused")
    await check(verdict("write", "Right", in: ["write it", "write it"]), .common, "an ordinary word is refused")
    await check(verdict("flour", "flower", in: ["flour", "flour"]), .notName, "a lowercase plain word is refused")
    await check(verdict("Whisper Foo", "Wispr Flow", in: twice, known: ["wispr flow"]), .known, "a term already listed is refused")
    // The believable misspelling a word list once picked up: only a spelling seen on screen
    // or typed is learned.
    await check(verdict("Whisper Foo", "Whisper Flow", in: twice), .unseen, "a spelling never seen is refused")
    await check(verdict("Whisper Foo", "Wispr Flow", in: twice, seen: []), .unseen, "nothing is learned without seen names")

    let six = [("Super base", "Supabase"), ("Vercell", "Vercel"), ("Marla", "Marlo"), ("Okafour", "Okafor"),
               ("Para keet", "Parakeet"), ("Fluid Audio", "FluidAudio")]
    let text = six.map(\.0).joined(separator: ". ")
    let verdicts = TermReview.judge(
        six.map { C(heard: $0.0, right: $0.1) }, transcripts: [text, text], wordList: [], seen: six.map(\.1))
    await check(verdicts.map(\.rejection), [nil, nil, nil, nil, nil, .overCap], "at most five terms per review")

    // A learned mishearing is offered to cleanup as a candidate, never swapped in by itself.
    let vocab = Vocabulary(terms: ["Wispr Flow"], misheard: [(heard: "Whisper Foo", term: "Wispr Flow")])
    await check(vocab.hints(in: "I use Whisper Foo daily."), [Vocabulary.Hint(span: "Whisper Foo", candidates: ["Wispr Flow"])],
                "a learned mishearing produces a hint")
    await check(Vocabulary(terms: ["Wispr Flow"]).hints(in: "I use Whisper Foo daily.").isEmpty, true,
                "without the learned pair there is no hint")
    await check(vocab.snapCase("I use Whisper Foo daily."), "I use Whisper Foo daily.", "no find-and-replace")
}

/// Retries after a failed review stay rare, so they cannot crowd out live cleanup's rate limit.
func reviewScheduleTests() async {
    let now = Date()
    func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
    await check(TermReview.isDue(now: now, lastRun: ago(2), failures: []), false, "no review within six hours of the last")
    await check(TermReview.isDue(now: now, lastRun: ago(7), failures: [ago(0.5)]), false, "a failed review waits an hour")
    await check(TermReview.isDue(now: now, lastRun: ago(7), failures: [ago(1.5)]), true, "and then retries")
    await check(TermReview.isDue(now: now, lastRun: nil, failures: [ago(1.5), ago(3), ago(5)]), false,
                "at most three tries in six hours")
}

/// Short plain dictations skip the rewrite; lists, corrections and several segments get it.
func composeRoutingTests() async {
    let calls = Calls()
    let counting = FakeCompose { req in _ = await calls.next(); return req.text }
    let plain = DictationSession(
        transcriber: ScriptedTranscriber(words: [1: "I think my focus is speed for now."], trace: Trace()),
        detector: LevelDetector(), cleanup: nil, composer: counting, inserter: RecordingInserter())
    let r = await plain.run(audio: stream(clip([0.1])))
    await check(await calls.count, 0, "a one-segment plain sentence makes no compose call")
    await check(r.compose.outcome, .skipped, "and reports the rewrite as skipped")

    let cued = DictationSession(
        transcriber: ScriptedTranscriber(words: [1: "First fix the login bug then ship it."], trace: Trace()),
        detector: LevelDetector(), cleanup: nil, composer: counting, inserter: RecordingInserter())
    _ = await cued.run(audio: stream(clip([0.1])))
    await check(await calls.count > 0, "a one-segment list composes")
    await check(ComposeAhead.worthComposing(segments: 2, text: "So I asked Claudia. To fix the tests."), true,
                "two segments compose")
    await check(ComposeAhead.worthComposing(segments: 1, text: "Meet Tuesday, no, Wednesday."), true, "a correction cue composes")
    await check(ComposeAhead.worthComposing(segments: 1, text: "Rewrite, rewrite. No no no no. The dog's rewrite is done."), true,
                "a restart composes even in one segment")
    await check(ComposeAhead.worthComposing(segments: 1, text: "I know what you mean."), false, "a plain sentence still skips")
}

/// Names from screen text: what the review may trust, and what cleanup may propose.
func screenTests() async {
    let text = """
    The build is up on TestFlight. However, Wispr Flow still crashes on iOS. Maya Okafor said she would look.
    Meeting moved to noon.
    """
    let names = ScreenNames.extract([text])
    for name in ["Wispr Flow", "TestFlight", "Maya Okafor", "iOS"] {
        await check(names.contains(name), "screen names pick \(name)")
    }
    for word in ["The", "However", "Meeting", "Wispr"] {
        await check(!names.contains(word), "screen names skip \(word)")
    }

    // Kept for a week at most, and never more than the cap.
    var seen = SeenNames()
    let now = Date()
    seen.see(["Old Name"], at: now.addingTimeInterval(-8 * 24 * 3600))
    seen.see(["Wispr Flow"], at: now)
    await check(seen.names, ["Wispr Flow"], "seen names older than a week are dropped")
    seen.see((0 ..< 600).map { "Name\($0)" }, at: now)
    await check(seen.entries.count, 500, "seen names are capped")

    // A name seen on screen this dictation passes the guard like a word-list term.
    let vocab = Vocabulary(terms: ["Supabase"])
    let input = "I switched to Whisper Flow today.", output = "I switched to Wispr Flow today."
    let widened = vocab.adding(["Wispr Flow", "Postgres"])
    await check(Faithfulness.rejection(input: input, output: output, vocabulary: widened), nil,
                "a name seen on screen that sounds like the heard words is accepted")
    await check(Faithfulness.rejection(input: "In pointers obviously.", output: "In Postgres obviously.", vocabulary: widened),
                .term, "a name seen on screen that does not sound like them is refused")
}
