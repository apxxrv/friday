import Foundation
@testable import FridayCore

private func frames(_ splitter: inout PauseSplitter, speech: Bool, ms: Int) -> [PauseSplitter.Segment] {
    var out: [PauseSplitter.Segment] = []
    for _ in 0 ..< ms / 10 {
        out += splitter.push(frame: [Float](repeating: speech ? 0.3 : 0, count: 160), probability: speech ? 1 : 0)
    }
    return out
}

func splitterTests() async {
    // 500 ms of silence closes a segment, padded 150 ms on each side; 490 ms does not.
    do {
        var s = PauseSplitter()
        _ = frames(&s, speech: false, ms: 1000)
        _ = frames(&s, speech: true, ms: 1000)
        await check(frames(&s, speech: false, ms: 490).count, 0, "490 ms silence keeps the segment open")
        let closed = frames(&s, speech: false, ms: 10)
        await check(closed.first?.samples.count, (150 + 1000 + 150) * 16, "500 ms silence closes, padded 150 ms each side")
    }
    // Under 250 ms of speech is dropped; 250 ms is kept.
    do {
        var s = PauseSplitter()
        _ = frames(&s, speech: true, ms: 240)
        await check(frames(&s, speech: false, ms: 600).count, 0, "240 ms of speech dropped")
        _ = frames(&s, speech: true, ms: 250)
        await check(frames(&s, speech: false, ms: 600).count, 1, "250 ms of speech kept")
    }
    // 14 s cap: continuous speech is cut at the quietest frame, and cutting loses no audio.
    do {
        var s = PauseSplitter()
        var out: [PauseSplitter.Segment] = []
        for i in 0 ..< 3000 { // 30 s
            // Frame 1000 (10 s) is a dip, the quietest in the second half of the first window.
            let p: Float = i == 1000 ? 0.6 : 1
            out += s.push(frame: [Float](repeating: 0.3, count: 160), probability: p)
        }
        out += s.finish()
        await check(out.allSatisfy { $0.samples.count <= 14 * 16000 }, "no segment over 14 s")
        await check(out.first?.samples.count, 1001 * 160, "cut at the quietest frame")
        await check(out.reduce(0) { $0 + $1.samples.count }, 3000 * 160, "cutting loses no audio")
    }
}

func numberTests() async {
    func n(_ input: String, _ expected: String, _ name: String) async {
        await check(NumberRules.normalize(input), expected, name)
    }
    await n("it costs two thousand four hundred dollars", "it costs $2,400", "dollars convert")
    await n("fifty and three were missing", "fifty and three were missing", "and does not join after a tens word")
    await n("I have three thirty page documents", "I have three thirty page documents", "not a time")
    await n("I may first try it", "I may first try it", "may needs a capital")
    await n("one two three go", "one two three go", "short digit strings stay words")
    // Overflow used to trap and kill the app.
    await n("hundred hundred hundred hundred hundred billion", "hundred hundred hundred hundred hundred billion",
            "overflowing number left as words")
    // The incident: a converter that glues digits together must be rejected by the round trip.
    let buggy = NumberRules.Converter(
        toWritten: { $0 == "two thousand four hundred dollars" ? "$200400" : $0 },
        toSpoken: NumberRules.Converter.english.toSpoken
    )
    await check(NumberRules.normalize("two thousand four hundred dollars", using: buggy), "two thousand four hundred dollars",
                "$200400 never reaches the text")
    await check(NumberRules.normalize("about two thousand two hundred and forty lines"), "about 2,240 lines",
                "a number freed from its stutter becomes digits on the second pass")
    await check(NumberRules.normalize("about 2,240 lines and 26 MB"), "about 2,240 lines and 26 MB", "the second pass leaves digits alone")
    await check(NumberRules.normalize("three thousand four and fifty."), "three thousand four and fifty.",
                "a big number split by a dropped word stays words, never 3,004 and 50")
    await check(NumberRules.normalize("between fifteen and twenty minutes"), "between 15 and 20 minutes", "two small numbers still convert")
    await check(NumberRules.normalize("two thousand and five"), "2,005", "a joined thousand-and still converts")
}

func cleanupTests() async {
    let text = "um I use superbase for the database today."
    await check(EditApplier.apply([CleanupEdit(find: "today.", replace: "today!")], to: text) == nil, "added punctuation rejected")
    await check(EditApplier.apply([CleanupEdit(find: "two", replace: "2")], to: "I have two cats") == nil, "number edits rejected")
    let rewrite = [CleanupEdit(find: "I use superbase for the database", replace: "My team relies on a hosted backend")]
    await check(EditApplier.apply(rewrite, to: text) == nil, "large change rejected")
    await check(EditApplier.apply([CleanupEdit(find: text, replace: "")], to: text) == nil, "deleting everything rejected")
    await check(EditApplier.apply([CleanupEdit(find: "um", replace: "")], to: "Put the umbrella um by the door."),
                "Put the umbrella by the door.", "um inside umbrella untouched")
    await check(EditApplier.apply([CleanupEdit(find: "um", replace: "")], to: "um I mean um yes") == nil, "ambiguous find rejected")

    // Prompt order: instructions and word list in the system message, so Groq's cache hits; transcript last.
    let req = CleanupRequest(text: "use superbase", wordList: ["Supabase"], hints: [Vocabulary.Hint(span: "superbase", candidates: ["Supabase"])])
    let system = GroqCleanup.systemPrompt(wordList: req.wordList), user = GroqCleanup.userMessage(req)
    await check(system.contains("- Supabase") && system.hasPrefix("You fix"), "word list lives in the static system prompt")
    await check(user.hasSuffix("Transcript:\nuse superbase"), "transcript is last")

    // Word-list swaps that eat a real word are false results.
    let words = Vocabulary(terms: ["FridayCore", "TestFlight", "Supabase"])
    await check(words.isSwallowingEdit(find: "Friday", replace: "FridayCore"), true, "a real word is not swapped for a term containing it")
    await check(words.isSwallowingEdit(find: "superbase", replace: "Supabase"), false, "a mishearing still gets fixed")

    // Names pulled from the word list or the screen into dictations where nobody said them.
    let names = Vocabulary(terms: ["Vercel", "Supabase", "Claude", "Postgres"], misheard: [(heard: "vigo", term: "Vercel")])
    func unfounded(_ find: String, _ replace: String) -> Bool {
        names.isUnfoundedEdit(find: find, replace: replace, hints: names.hints(in: find))
    }
    for (find, replace) in [("Fable", "Vercel"), ("pointers", "Postgres"), ("to Fable", "to Vercel"), ("Friday", "FridayCore")] {
        await check(unfounded(find, replace), true, "not said: \(find) -> \(replace)")
    }
    for (find, replace) in [("Versel", "Vercel"), ("superbase", "Supabase"), ("clot code", "Claude code"), ("cloud", "Claude"),
                            ("Friday core", "FridayCore"), ("vigo", "Vercel"), ("let", "send")] {
        await check(unfounded(find, replace), false, "still fixed: \(find) -> \(replace)")
    }
    await check(Faithfulness.rejection(input: "It again said Friday here.", output: "It again said FridayCore here.", vocabulary: names),
                .term, "a rewrite cannot grow a word into a name either")
}

func privacyTests() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("friday-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(url: dir.appendingPathComponent("history.jsonl"))
    do {
        try await store.append(HistoryEntry(date: Date(), rawText: "a", text: "A", releaseToInsertMs: 300))
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("history.jsonl").path)[.posixPermissions] as? Int
        await check(mode, 0o600, "history file is 0600")
    } catch {
        await check(false, "history write failed: \(error)")
    }

    // What the dashboard lists and deletes.
    do {
        try await store.append(HistoryEntry(date: Date(), rawText: "b", text: "B", releaseToInsertMs: 300))
        let handle = try FileHandle(forWritingTo: dir.appendingPathComponent("history.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{half a li\n".utf8))
        try handle.close()
        try await store.append(HistoryEntry(date: Date(), rawText: "c", text: "C", releaseToInsertMs: 300))
        await check(await store.recent(2).map(\.text), ["C", "B"], "newest first, past a damaged line")
        try await store.deleteAll()
        await check(await store.recent(2).isEmpty, "deleted history is gone")
        try await store.deleteAll()
    } catch {
        await check(false, "history could not be deleted: \(error)")
    }

    // The logger takes enums and numbers only; this pins the shape of what it can emit.
    let (lines, sink) = AsyncStream.makeStream(of: String.self)
    let log = Log { line in sink.yield(line) }
    log.record(.dictationFinished, durationMs: 120, count: 3, error: .audioFailed)
    sink.finish()
    var seen: [String] = []
    for await line in lines { seen.append(line) }
    await check(seen, ["event=dictationFinished ms=120 count=3 error=audioFailed"], "log line carries only event, ms, count, error kind")
}

func shapeTests() async {
    let vocab = Vocabulary(terms: ["Supabase"])
    func fit(_ text: String, after preceding: String?) -> String { TextShape.fit(text, after: preceding, vocabulary: vocab) }

    // Each Fn hold once landed glued to the sentence before it.
    await check(fit("So there should be.", after: "playing on the screen."), " So there should be.", "space after a sentence")
    await check(fit("So we go.", after: "and then"), " so we go.", "mid-sentence lowercases a common word")
    // Mid-sentence, a capital that may mark a name stays.
    await check(fit("I think so.", after: "and"), " I think so.", "keeps I")
    await check(fit("Supabase is down.", after: "and"), " Supabase is down.", "keeps vocabulary terms")
    await check(fit("Mateo said so.", after: "and"), " Mateo said so.", "an unknown word keeps its capital: it may be a name")

    // Segments of one dictation: a pause is not a sentence end.
    await check(TextShape.join(["to sort of", "You know like mute it."], vocabulary: vocab),
                "to sort of you know like mute it.", "a segment continues an unfinished sentence")

    // Lists: kept on their own lines where the field holds several, flattened where it holds one.
    await check(fit("1. Fix the bug\n2. Ship it", after: "Two things."), "\n1. Fix the bug\n2. Ship it", "a list starts on its own line")
    await check(fit("Plan:\n1. Fix the bug", after: "\n"), "Plan:\n1. Fix the bug", "a list at a line start is left alone")
    await check(TextShape.singleLine("Plan:\n1. Fix the bug\n2. Ship it"), "Plan: 1. Fix the bug 2. Ship it", "single-line fields get one line")

    await check(TextShape.removeFillers("Um."), "", "filler-only segment is empty")
    await check(TextShape.removeFillers("You know like umbrella, mm-hmm."), "You know like umbrella, mm-hmm.",
                "only standalone fillers")
}
