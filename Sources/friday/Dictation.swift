import AppKit
import FridayCore

/// Hold Fn, talk, release: the whole dictation loop. The pill is only told what happened;
/// nothing here waits for it.
@MainActor
final class Dictation {
    private let parakeet = ParakeetTranscriber()
    private let pill: Pill
    private let mic: Microphone
    let history = HistoryStore(url: AppFiles.directory.appendingPathComponent("history.jsonl"))
    private let outputMute = OutputMute()
    private let insertMemory = InsertMemory()
    private let corrections = CorrectionWatch()
    private var detector: SileroDetector?
    private var cleanup: GroqCleanup?
    private var trigger: FnTrigger?
    private var review: TermReviewSchedule?
    private var active: (session: DictationSession, stream: Int)?
    /// Fn is held, and dictations not yet finished (inserted and saved); the term review waits for both.
    private var pressed = false
    private var inFlight = 0
    /// When the last dictation ended; the review leaves the rate limit to live cleanup for a while after.
    private var lastDictation: ContinuousClock.Instant?
    /// Bumped on every key-down so a release can tell whether its own hold is still the current one.
    private var hold = 0
    private var last: Task<Void, Never>?

    /// For the dashboard: told after a dictation is saved and when the model or the key changes.
    var onChange: () -> Void = {}
    private(set) var speechModel = SpeechModelState.loading(nil) { didSet { if speechModel != oldValue { onChange() } } }
    var hasCleanup: Bool { cleanup != nil }

    init(pill: Pill) {
        self.pill = pill
        mic = Microphone { [weak pill] level in pill?.hear(rms: level) }
    }

    func start() async {
        outputMute.recover()
        if !AXIsProcessTrusted() { pill.send(.notice(.accessibilityMissing)) }
        // Together, so a first-run download goes on while the user answers the permission prompts.
        async let models: Void = loadModels()
        await waitForMicrophone()
        await models
        await parakeet.startKeepingWarm()
        await mic.warm()
        let trigger = FnTrigger { [weak self] event in self?.handle(event) }
        trigger.start()
        self.trigger = trigger
        // Last: a Keychain prompt can wait on the user, and dictation works without the key.
        if let key = await Keychain.groqKey() {
            use(key: key)
        } else {
            Log.standard.record(.dictationFinished, error: .cleanupKeyMissing)
        }
    }

    /// Turns cleanup on with `key`, or off with nil. Dictations already running keep what they started with.
    func use(key: String?) {
        review?.stop()
        review = nil
        cleanup = key.map { GroqCleanup(apiKey: $0) }
        onChange()
        guard let cleanup else { return }
        // Not awaited: a slow network must not hold up the Fn key.
        Task { await cleanup.prewarm() }
        let review = TermReviewSchedule(provider: cleanup) { [weak self] in
            self.map {
                $0.pressed || $0.inFlight > 0
                    || $0.lastDictation.map { .now - $0 < TermReviewSchedule.quiet } == true
            } ?? true
        }
        review.start()
        self.review = review
    }

    func stop() { outputMute.release() }

    /// Permission can be granted later in System Settings, so a refusal is not the end.
    private func waitForMicrophone() async {
        guard !(await Microphone.requestPermission()) else { return }
        Log.standard.record(.dictationFinished, error: .micDenied)
        pill.send(.notice(.micDenied))
        while !(await Microphone.requestPermission()) { try? await Task.sleep(for: .seconds(2)) }
    }

    /// Without the models Fn does nothing, so a failed load (no network on first run, a half-finished
    /// download) says so and tries again rather than leaving a dead app.
    private func loadModels() async {
        var wait: Duration = .seconds(5)
        while true {
            do {
                try await parakeet.load { [weak self] fraction in
                    Task { @MainActor in
                        // Reports can arrive after the load has ended.
                        if let self, case .loading = self.speechModel { self.speechModel = .loading(fraction) }
                    }
                }
                detector = try await SileroDetector()
                speechModel = .ready
                return
            } catch {
                Log.standard.record(.dictationFinished, error: .modelLoadFailed)
                speechModel = .failed
                pill.send(.notice(.modelLoadFailed))
                try? await Task.sleep(for: wait)
                speechModel = .loading(nil)
                wait = min(wait * 2, .seconds(60))
            }
        }
    }

    private func handle(_ event: FnEvent) {
        switch event {
        case .holdBegan: begin()
        case .holdEnded: end()
        case .doubleTap: fixSelection()
        }
    }

    /// Fixes the English of the selected text with the cleanup model, thinking hard because nobody
    /// asked for speed here. Shares the hold counter so the pill can tell it apart from a dictation.
    private func fixSelection() {
        guard !pressed else { return }
        hold += 1
        let id = hold, pill = pill
        guard let cleanup else {
            pill.send(.failed(.fixFailed, dictation: id))
            return
        }
        pill.send(.fixBegan(dictation: id))
        let words = AppFiles.vocabulary().terms
        Task {
            let started = ContinuousClock.now
            guard let selection = await Task.detached(priority: .userInitiated, operation: { SelectionFix.read() }).value
            else {
                Log.standard.record(.fixFinished, error: .nothingSelected)
                pill.send(.failed(.nothingSelected, dictation: id))
                return
            }
            guard let fixed = try? await cleanup.fix(selection.text, wordList: words) else {
                Log.standard.record(.fixFinished, durationMs: (ContinuousClock.now - started).ms, error: .fixFailed)
                pill.send(.failed(.fixFailed, dictation: id))
                return
            }
            let outcome = await Task.detached(priority: .userInitiated) { await SelectionFix.replace(selection, with: fixed) }.value
            Log.standard.record(.fixFinished, durationMs: (ContinuousClock.now - started).ms, count: selection.text.count)
            pill.send(.inserted(outcome, dictation: id))
        }
    }

    private func begin() {
        guard let detector else { return }
        pressed = true
        hold += 1
        let hold = hold
        pill.send(.holdBegan(dictation: hold))
        // Before the word list is read, so a word fixed by hand since the last dictation is already in it.
        corrections.check()
        // Read alongside capture, never in front of it.
        let screen = Task.detached(priority: .userInitiated) {
            let started = ContinuousClock.now
            let context = ScreenReader.read()
            Log.standard.record(.screenRead, durationMs: (ContinuousClock.now - started).ms, count: context.names.count)
            let names = context.names
            Task.detached(priority: .utility) { AppFiles.see(names) }
            return context
        }
        // A fresh inserter per dictation: each remembers its own target field.
        let words = AppFiles.vocabulary()
        let inserter = OrderedInserter(
            base: AccessibilityInserter(vocabulary: words.terms, memory: insertMemory, corrections: corrections),
            previous: last)
        let session = DictationSession(
            transcriber: parakeet, detector: detector, cleanup: cleanup, composer: cleanup,
            inserter: inserter, vocabulary: words.terms, misheard: words.misheard)
        let mic = mic, history = history, pill = pill, outputMute = outputMute
        inFlight += 1
        last = Task {
            defer {
                self.inFlight -= 1
                self.lastDictation = .now
            }
            guard await inserter.captureTarget() else {
                Log.standard.record(.dictationFinished, error: .secureField)
                pill.send(.failed(.secureField, dictation: hold))
                return
            }
            let (stream, audio) = await mic.start()
            // The key may already be up by the time the mic has started.
            if self.hold == hold, self.active == nil {
                self.active = (session, stream)
                if OutputMute.enabled { outputMute.engage() }
            } else {
                await mic.stop(stream)
            }
            let result = await session.run(audio: audio, screen: screen)
            if self.active?.session === session { self.active = nil }
            // The text is already in place; only now does the pill move.
            pill.send(result.outcome.map { .inserted($0, dictation: hold) } ?? .nothingInserted(dictation: hold))
            Log.standard.record(.dictationFinished, durationMs: result.releaseToInsertMs, count: result.segments)
            if let outcome = result.compose.outcome {
                Log.standard.record(
                    .composeFinished, durationMs: result.compose.callMs, count: result.compose.calls,
                    outcome: outcome, reason: result.compose.reason)
            }
            guard result.outcome != nil else { return }
            try? await history.append(HistoryEntry(
                date: Date(), rawText: result.rawText, text: result.text,
                releaseToInsertMs: result.releaseToInsertMs))
            self.onChange()
        }
    }

    private func end() {
        pressed = false
        hold += 1
        pill.send(.holdEnded)
        guard let (session, stream) = active else {
            outputMute.release()
            return
        }
        active = nil
        Task {
            await session.markReleased()
            await session.waitForWordEnd()
            await mic.stop(stream)
            // Only now, so media does not come back on over the last word. A new hold keeps it muted.
            if !pressed { outputMute.release() }
        }
    }
}
