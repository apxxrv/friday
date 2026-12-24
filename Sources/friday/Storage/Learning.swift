import ApplicationServices
import FridayCore
import Synchronization

/// Looks once for a hand correction to the last inserted dictation: 60 s after the insert, or at
/// the next Fn key-down if that comes first. A word the user fixed joins the dictionary, so the
/// next dictation already knows it.
final class CorrectionWatch: Sendable {
    private struct Pending: @unchecked Sendable {
        /// AX elements are immutable handles; this one is only read.
        let element: AXUIElement
        let inserted: String
        let before: String
        let after: String
        let id: Int
    }

    private struct State {
        var pending: Pending?
        var lastID = 0
    }

    /// Long enough for a fix made after rereading, as other dictation apps watch for.
    private static let delay: Duration = .seconds(60)
    private let state = Mutex(State())

    func watch(_ element: AXUIElement, inserted: String, before: String, after: String) {
        let id = state.withLock { s in
            s.lastID += 1
            s.pending = Pending(element: element, inserted: inserted, before: before, after: after, id: s.lastID)
            return s.lastID
        }
        Task.detached { [weak self] in
            try? await Task.sleep(for: Self.delay)
            self?.check(only: id)
        }
    }

    /// Runs the pending look now, if there is one.
    func check() { check(only: nil) }

    private func check(only id: Int?) {
        let taken = state.withLock { s -> Pending? in
            guard let p = s.pending, id == nil || p.id == id else { return nil }
            s.pending = nil
            return p
        }
        guard let taken, let now = AccessibilityInserter.readableValue(taken.element),
              let term = Corrections.learned(inserted: taken.inserted, before: taken.before, after: taken.after, now: now)
        else { return }
        AppFiles.learn(term)
        // A spelling the user typed is one the term review may trust.
        AppFiles.see([term])
    }
}

/// At most every six hours, and only after a few quiet minutes, asks the cleanup model which names and
/// terms the transcriber keeps mishearing. The ones `TermReview` believes join the dictionary.
@MainActor
final class TermReviewSchedule {
    /// The review shares Groq's rate limit with live cleanup, so it waits this long after any dictation.
    static let quiet: Duration = .seconds(3 * 60)
    /// Often enough to find a quiet stretch; `TermReview.isDue` keeps the actual runs rare.
    private static let tick: Duration = .seconds(5 * 60)
    /// Fewer new dictations than this is too little to see anything recur.
    private nonisolated static let minFresh = 5
    private nonisolated static let stamp = AppFiles.directory.appendingPathComponent("review-last-run")
    private nonisolated static let failures = AppFiles.directory.appendingPathComponent("review-failures")
    private nonisolated static let history = AppFiles.directory.appendingPathComponent("history.jsonl")

    private let provider: any TermReviewProvider
    private let isBusy: @MainActor () -> Bool
    private var running = false
    private var loop: Task<Void, Never>?
    /// FRIDAY_REVIEW_NOW=1 runs one review at launch without waiting for the six hours or the count.
    private var forced = ProcessInfo.processInfo.environment["FRIDAY_REVIEW_NOW"] == "1"

    init(provider: any TermReviewProvider, isBusy: @escaping @MainActor () -> Bool) {
        self.provider = provider
        self.isBusy = isBusy
    }

    func stop() { loop?.cancel() }

    func start() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: Self.tick)
            }
        }
    }

    /// A dictation in progress or just finished skips this tick; the next one tries again.
    private func tick() {
        guard !running, !isBusy() else { return }
        running = true
        let force = forced, provider = provider
        forced = false
        Task.detached(priority: .utility) {
            await Self.reviewIfDue(force: force, provider: provider)
            await MainActor.run { self.running = false }
        }
    }

    private nonisolated static func reviewIfDue(force: Bool, provider: any TermReviewProvider) async {
        let started = Date()
        let lastRun = dates(in: stamp).first
        let failed = dates(in: failures).filter { started.timeIntervalSince($0) < TermReview.interval }
        if !force, !TermReview.isDue(now: started, lastRun: lastRun, failures: failed) { return }
        guard let data = FileManager.default.contents(atPath: history.path) else { return }
        let fresh = TermReview.dictations(jsonLines: data).filter { d in lastRun.map { d.date > $0 } ?? true }
        guard fresh.count >= (force ? 1 : minFresh) else { return }
        do {
            let outcome = try await TermReview.run(
                fresh.map(\.rawText), wordList: AppFiles.vocabulary().terms, seen: AppFiles.seenNames(),
                provider: provider)
            for term in outcome.accepted { AppFiles.learn(term.right, wrong: term.heard, source: "review") }
            write([started], to: stamp)
            try? FileManager.default.removeItem(at: failures)
            Log.standard.record(
                .reviewFinished, durationMs: outcome.callMs, count: outcome.reviewed,
                candidates: outcome.verdicts.count, accepted: outcome.accepted.count)
        } catch {
            write(failed + [started], to: failures)
            Log.standard.record(.reviewFinished, error: TermReview.errorKind(error))
        }
    }

    /// One ISO 8601 date per line.
    private nonisolated static func dates(in url: URL) -> [Date] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let formatter = ISO8601DateFormatter()
        return text.split(whereSeparator: \.isNewline).compactMap { formatter.date(from: String($0)) }
    }

    private nonisolated static func write(_ dates: [Date], to url: URL) {
        let formatter = ISO8601DateFormatter()
        let data = Data(dates.map { formatter.string(from: $0) }.joined(separator: "\n").utf8)
        let fm = FileManager.default
        fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
