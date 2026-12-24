import AppKit
import FridayCore
import SwiftUI

/// Everything the dashboard shows. Reads only while the window is open.
@MainActor
final class DashboardModel: ObservableObject {
    enum KeyCheck: Equatable {
        case none, checking, saved, rejected, offline, notStored

        var message: String? {
            switch self {
            case .none: nil
            case .checking: "Checking the key with Groq."
            case .saved: "Saved. Cleanup is on."
            case .rejected: "Groq didn't accept that key. Copy it again and paste the whole thing."
            case .offline: "Couldn't reach Groq to check the key. Check your connection and save again."
            case .notStored: "macOS didn't let Friday save the key. Unlock your login keychain and save again."
            }
        }
    }

    @Published private(set) var setup = SystemSetup.current()
    @Published private(set) var speechModel = SpeechModelState.loading(nil)
    @Published private(set) var hasKey = false
    @Published private(set) var keyCheck = KeyCheck.none
    @Published private(set) var days: [Day] = []
    @Published private(set) var words: [Word] = []

    struct Day: Identifiable {
        let id: Date
        let entries: [HistoryEntry]
    }

    private let dictation: Dictation
    private var watching: Task<Void, Never>?
    private static let shownDictations = 100

    init(dictation: Dictation) {
        self.dictation = dictation
        dictation.onChange = { [weak self] in self?.refresh() }
    }

    var isReady: Bool { setup.microphone && setup.accessibility && speechModel == .ready }

    /// Permissions change in System Settings without telling anyone, so they are polled while someone is looking.
    func appear() {
        refresh()
        words = AppFiles.words()
        watching?.cancel()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                let now = SystemSetup.current()
                if let self, self.setup != now { self.setup = now }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func disappear() {
        watching?.cancel()
        watching = nil
        keyCheck = .none
    }

    private func refresh() {
        speechModel = dictation.speechModel
        hasKey = dictation.hasCleanup
        guard watching != nil || days.isEmpty else { return }
        Task {
            let recent = await dictation.history.recent(Self.shownDictations)
            let calendar = Calendar.current
            days = Dictionary(grouping: recent) { calendar.startOfDay(for: $0.date) }
                .map { Day(id: $0.key, entries: $0.value) }.sorted { $0.id > $1.id }
            words = AppFiles.words()
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func deleteHistory() {
        Task {
            try? await dictation.history.deleteAll()
            // Read back rather than assumed, so a failed delete stays visible.
            refresh()
        }
    }

    func add(_ term: String, heardAs heard: String) {
        AppFiles.add(Word(term: term, heard: heard.isEmpty ? nil : heard))
        words = AppFiles.words()
    }

    func remove(_ word: Word) {
        AppFiles.forget(word)
        words = AppFiles.words()
    }

    /// The key is stored only once Groq has accepted it, so a bad paste never looks like it worked.
    func save(key: String) async -> Bool {
        keyCheck = .checking
        keyCheck = switch await GroqCleanup(apiKey: key).check() {
        case .rejected: .rejected
        case .unreachable: .offline
        case .accepted: await Keychain.setGroqKey(key) ? .saved : .notStored
        }
        if keyCheck == .saved { dictation.use(key: key) }
        return keyCheck == .saved
    }

    func removeKey() async {
        guard await Keychain.setGroqKey(nil) else { return }
        keyCheck = .none
        dictation.use(key: nil)
    }
}
