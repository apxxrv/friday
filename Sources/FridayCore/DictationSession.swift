import Foundation

public struct DictationResult: Sendable {
    /// Transcriber output before any rules.
    public var rawText: String
    public var text: String
    /// Nil when there was nothing to insert.
    public var outcome: InsertOutcome?
    /// Key release (`markReleased`, else the end of the audio stream) until the insert call returned.
    public var releaseToInsertMs: Int
    public var segments: Int
    public var compose: ComposeReport
}

/// Owns the order of a dictation: audio -> pause split -> transcribe each segment as it
/// closes -> number and vocabulary rules -> cleanup -> exactly one insert. Cleanup has two paths:
/// a rewrite of the whole dictation, composed while the user talks and checked by `Faithfulness`,
/// and per-sentence edits, which are always prepared and used whenever the rewrite is not. A
/// one-segment dictation with no list or self-correction cue skips the rewrite.
public actor DictationSession {
    private let detector: any SpeechDetector
    private let inserter: any TextInserter
    private let composer: (any ComposeProvider)?
    private let stage: Stage
    private let gate: ReleaseGate
    private var running = false
    private var releasedAt: ContinuousClock.Instant?
    /// Whether the newest audio frame held speech.
    private var speaking = false

    /// `cleanupTimeout` is one budget for all cleanup, counted from key release. `transcribeTimeout`
    /// only stops a hung transcriber from hanging the session; a slow transcription is waited for.
    public init(
        transcriber: any Transcriber, detector: any SpeechDetector, cleanup: (any CleanupProvider)?,
        composer: (any ComposeProvider)? = nil, inserter: any TextInserter, vocabulary: [String] = [],
        misheard: [(heard: String, term: String)] = [],
        cleanupTimeout: Duration = .seconds(5), transcribeTimeout: Duration = .seconds(10)
    ) {
        self.detector = detector
        self.inserter = inserter
        self.composer = composer
        gate = ReleaseGate(cleanupTimeout: cleanupTimeout)
        stage = Stage(
            transcriber: transcriber, cleanup: cleanup, vocabulary: Vocabulary(terms: vocabulary, misheard: misheard),
            gate: gate, transcribeTimeout: transcribeTimeout
        )
    }

    /// The app calls this at key-up, before the audio stream has finished delivering its tail.
    /// Starts the cleanup budget and the release-to-insert clock. Ignored when no dictation is running.
    public func markReleased() async {
        guard running, releasedAt == nil else { return }
        let now = ContinuousClock.now
        releasedAt = now
        await gate.release(at: now)
    }

    /// People let go of the key on their last syllable. The app calls this between key-up and stopping
    /// the mic: it returns at once in silence, and otherwise when the word ends or `limit` passes.
    public func waitForWordEnd(atMost limit: Duration = .milliseconds(200)) async {
        let deadline = ContinuousClock.now + limit
        while running, speaking, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Returns once the stream has ended (key released) and the text is inserted. `screen` is what
    /// was on screen at key-down; cleanup waits for it, so it must finish quickly.
    public func run(audio: AsyncStream<[Float]>, screen: Task<ScreenContext, Never>? = nil) async -> DictationResult {
        running = true
        releasedAt = nil
        speaking = false
        await gate.reset()
        defer { running = false }
        await detector.reset()
        var splitter = PauseSplitter()
        let base = stage.vocabulary
        let context = Task {
            let seen = await screen?.value ?? ScreenContext()
            return DictationContext(screen: seen, vocabulary: base.adding(seen.names))
        }
        let ahead = composer.map { ComposeAhead(composer: $0, vocabulary: base, context: context) }
        var jobs = Jobs(stage: stage, ahead: ahead, context: context)
        var pending: [Float] = []
        let frameSize = detector.frameSamples

        for await chunk in audio {
            pending += chunk
            while pending.count >= frameSize {
                let frame = Array(pending.prefix(frameSize))
                pending.removeFirst(frameSize)
                await ingest(frame, &splitter, &jobs)
            }
        }
        if !pending.isEmpty {
            await ingest(pending + [Float](repeating: 0, count: frameSize - pending.count), &splitter, &jobs)
        }
        jobs.add(splitter.finish())
        jobs.discardSpeculation()
        let released = releasedAt ?? ContinuousClock.now
        await gate.release(at: released)

        var ruled: [Stage.Ruled] = []
        for job in jobs.all { ruled.append(await job.ruled.value) }
        let raw = ruled.compactMap(\.raw).filter { !$0.isEmpty }.joined(separator: " ")
        let ruledText = TextShape.join(ruled.map(\.text), vocabulary: stage.vocabulary)

        var composed: String?
        var report = ComposeReport()
        if let ahead, !ruledText.isEmpty {
            if ComposeAhead.worthComposing(segments: ruled.count { !$0.text.isEmpty }, text: ruledText) {
                if let deadline = await gate.deadline { (composed, report) = await ahead.final(ruledText, deadline: deadline) }
                await ahead.close()
            } else {
                report = await ahead.skip()
            }
        } else {
            await ahead?.close()
        }
        let shaped: String
        if let composed {
            for job in jobs.all { job.cleaned.cancel() }
            shaped = composed
        } else {
            var cleaned: [String] = []
            for job in jobs.all { cleaned.append(await job.cleaned.value) }
            shaped = TextShape.join(cleaned, vocabulary: stage.vocabulary)
        }
        // Again after cleanup: a stutter ("two two thousand") blocks the number rules until it is removed.
        let text = shaped.split(separator: "\n", omittingEmptySubsequences: false)
            .map { NumberRules.normalize(String($0)) }.joined(separator: "\n")
        var outcome: InsertOutcome?
        if !text.isEmpty { outcome = await inserter.insert(text) }
        return DictationResult(
            rawText: raw, text: text, outcome: outcome, releaseToInsertMs: (ContinuousClock.now - released).ms,
            segments: jobs.all.count, compose: report
        )
    }

    /// Silence on the open segment after which its job starts speculatively: people usually stop
    /// talking 200-500 ms before letting go of the key. Not below `PauseSplitter.pad`, so the
    /// snapshot already holds the whole trailing pad and matches the segment closed later.
    private static let speculateAfterSilence = 0.2

    private func ingest(_ frame: [Float], _ splitter: inout PauseSplitter, _ jobs: inout Jobs) async {
        // A failing detector counts as speech: better one long segment than lost audio.
        let probability = (try? await detector.speechProbability(frame)) ?? 1
        speaking = probability >= PauseSplitter.speechThreshold
        jobs.add(splitter.push(frame: frame, probability: probability))
        if probability >= PauseSplitter.speechThreshold {
            jobs.discardSpeculation()
        } else if jobs.speculation == nil, let next = splitter.tentative(afterSilence: Self.speculateAfterSilence) {
            jobs.speculate(next)
        }
    }
}

/// Segment jobs in speech order, plus at most one speculative job for the still-open segment.
private struct Jobs {
    /// `ruled` is the transcript after the rules; `cleaned` adds the per-sentence edits on top.
    struct Job {
        var segment: PauseSplitter.Segment
        var index: Int
        var ruled: Task<Stage.Ruled, Never>
        var cleaned: Task<String, Never>

        func cancel() { ruled.cancel(); cleaned.cancel() }
    }

    let stage: Stage
    let ahead: ComposeAhead?
    let context: Task<DictationContext, Never>
    private(set) var all: [Job] = []
    private(set) var speculation: Job?
    /// The last discarded speculation. The next one waits for it, so the serial transcriber
    /// never holds more than one speculative call ahead of a real segment.
    private var discarded: Task<Stage.Ruled, Never>?

    /// Written out because Swift 6.2 makes the implicit one private.
    init(stage: Stage, ahead: ComposeAhead?, context: Task<DictationContext, Never>) {
        self.stage = stage
        self.ahead = ahead
        self.context = context
    }

    /// A closed segment adopts the speculative job only when it is the identical segment (same
    /// samples, start and speech ranges) in the same place, which means no speech arrived after the
    /// snapshot. Any other close makes the speculation stale.
    mutating func add(_ closed: [PauseSplitter.Segment]) {
        guard !closed.isEmpty else { return }
        let stage = self.stage
        for segment in closed {
            if let s = speculation, s.segment == segment, s.index == all.count {
                all.append(s)
                speculation = nil
            } else {
                all.append(job(segment, index: all.count, ruled: Task.detached { await stage.rule(segment) }))
            }
        }
        discardSpeculation()
    }

    mutating func speculate(_ segment: PauseSplitter.Segment) {
        let stage = self.stage, previous = discarded
        let ruled = Task.detached {
            _ = await previous?.value
            if Task.isCancelled { return Stage.Ruled(raw: nil, text: "") }
            return await stage.rule(segment)
        }
        speculation = job(segment, index: all.count, ruled: ruled)
    }

    /// Nothing from a discarded job reaches the output: it is cancelled and never joined.
    mutating func discardSpeculation() {
        guard let s = speculation else { return }
        s.cancel()
        discarded = s.ruled
        speculation = nil
    }

    /// Each finished rules step feeds the compose-ahead and the per-sentence edits.
    private func job(_ segment: PauseSplitter.Segment, index: Int, ruled: Task<Stage.Ruled, Never>) -> Job {
        let stage = self.stage, context = self.context
        let cleaned = Task.detached {
            let r = await ruled.value
            if Task.isCancelled { return "" }
            return await stage.clean(r.text, context: await context.value)
        }
        if let ahead {
            Task.detached {
                let r = await ruled.value
                // A failed segment reports empty text so the segments after it still compose ahead.
                guard !ruled.isCancelled else { return }
                await ahead.ready(index: index, text: r.text)
            }
        }
        return Job(segment: segment, index: index, ruled: ruled, cleaned: cleaned)
    }
}

/// The cleanup budget: one deadline for every sentence, set when the key is released.
actor ReleaseGate {
    private let cleanupTimeout: Duration
    private(set) var deadline: ContinuousClock.Instant?

    init(cleanupTimeout: Duration) { self.cleanupTimeout = cleanupTimeout }

    func release(at instant: ContinuousClock.Instant) {
        if deadline == nil { deadline = instant + cleanupTimeout }
    }

    func reset() { deadline = nil }
}

/// Everything a segment goes through after the splitter closes it. Holds no mutable state,
/// so segments run concurrently while the user keeps talking.
struct Stage: Sendable {
    struct Ruled: Sendable {
        /// Nil when transcription failed.
        var raw: String?
        /// After the number, vocabulary, filler and stutter rules.
        var text: String
    }

    private static let safetyNetSeconds = 0.3
    /// Token timings are tight around the sound; widen them so the small gaps between words are not "uncovered".
    private static let tokenSlack = 0.1

    let transcriber: any Transcriber
    let cleanup: (any CleanupProvider)?
    let vocabulary: Vocabulary
    let gate: ReleaseGate
    let transcribeTimeout: Duration

    func rule(_ segment: PauseSplitter.Segment) async -> Ruled {
        var transcript = await transcribe(segment.samples)
        // One retry per segment, never the whole clip: long audio takes the transcriber's lossy chunked path.
        // A discarded speculation makes no further calls.
        if !Task.isCancelled, transcript == nil || Self.uncoveredSpeech(segment, transcript) > Self.safetyNetSeconds {
            if let again = await transcribe(segment.samples),
               transcript.map({ Self.wordCount(again.text) >= Self.wordCount($0.text) }) ?? true {
                transcript = again
            }
        }
        guard let transcript, !Task.isCancelled else { return Ruled(raw: transcript?.text, text: "") }
        return Ruled(raw: transcript.text, text: applyRules(transcript.text))
    }

    /// Runs to the end even when the job is cancelled: the transcriber serves one call at a time,
    /// so a discarded speculation must be seen to finish before the next one is queued.
    private func transcribe(_ samples: [Float]) async -> Transcript? {
        let transcriber = self.transcriber, timeout = transcribeTimeout
        return await Task { try? await withDeadline(timeout) { try await transcriber.transcribe(samples) } }.value
    }

    private static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// Seconds of this segment's detected speech that no token covers. A failed or empty
    /// transcript counts the whole speech as uncovered.
    private static func uncoveredSpeech(_ segment: PauseSplitter.Segment, _ transcript: Transcript?) -> Double {
        guard let transcript, !transcript.text.isEmpty || !transcript.tokens.isEmpty else { return segment.speechSeconds }
        if transcript.tokens.isEmpty { return 0 }
        let covers = transcript.tokens.map {
            (segment.startSeconds + $0.start - tokenSlack) ..< (segment.startSeconds + $0.end + tokenSlack)
        }
        return segment.speech.reduce(0) { $0 + $1.upperBound - $1.lowerBound - coveredLength(of: $1, by: covers) }
    }

    private static func coveredLength(of range: Range<Double>, by covers: [Range<Double>]) -> Double {
        var covered = 0.0, cursor = range.lowerBound
        for c in covers.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let lo = max(c.lowerBound, cursor), hi = min(c.upperBound, range.upperBound)
            if hi > lo { covered += hi - lo; cursor = hi }
        }
        return covered
    }

    private func applyRules(_ raw: String) -> String {
        // Fillers go first: "I um I think" is a stutter only once the "um" is gone.
        TextShape.removeStutters(TextShape.removeFillers(
            vocabulary.snapCase(NumberRules.normalize(raw.trimmingCharacters(in: .whitespacesAndNewlines)))))
    }

    /// Per-sentence cleanup edits on rule-processed text.
    func clean(_ ruled: String, context: DictationContext) async -> String {
        guard !ruled.isEmpty else { return "" }
        let sentences = Self.sentences(ruled)
        let cleaned = await withTaskGroup(of: (Int, String).self) { group in
            for (i, sentence) in sentences.enumerated() {
                group.addTask { (i, await cleanSentence(sentence, context: context)) }
            }
            var all: [(Int, String)] = []
            for await r in group { all.append(r) }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return cleaned.joined(separator: " ")
    }

    /// Falls back to the sentence as it was on timeout, error, rejected or unappliable edits.
    private func cleanSentence(_ sentence: String, context: DictationContext) async -> String {
        guard let cleanup else { return sentence }
        let widened = context.vocabulary
        let hints = widened.hints(in: sentence)
        let request = CleanupRequest(text: sentence, wordList: vocabulary.terms, hints: hints, screen: context.screen)
        do {
            let gate = self.gate
            let edits = try await race({ try await cleanup.edits(for: request) }) {
                // The budget starts at release, which may come after this call began.
                while true {
                    if let deadline = await gate.deadline {
                        try await Task.sleep(until: deadline)
                        throw CleanupError.timeout
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            // The model likes to pull in names from the word list and the screen; keep only those that were said.
            let safe = edits.filter { !widened.isUnfoundedEdit(find: $0.find, replace: $0.replace, hints: hints) }
            if let applied = EditApplier.apply(safe, to: sentence) { return applied }
        } catch {}
        return sentence
    }

    /// Splits after . ! ? that end a word; the punctuation stays with its sentence.
    private static func sentences(_ text: String) -> [String] {
        var out: [String] = [], current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            if ".!?".contains(ch), i + 1 < chars.count, chars[i + 1] == " " {
                out.append(current.trimmingCharacters(in: .whitespaces)); current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { out.append(rest) }
        return out
    }
}
