import Foundation
import FridayCore
import Synchronization

/// One entry of the word list.
struct Word: Identifiable, Hashable {
    var term: String
    /// What the transcriber tends to write instead, when known.
    var heard: String?
    var id: String { term.lowercased() }
}

enum AppFiles {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Friday", isDirectory: true)

    /// The user's own words (names, products), read from the dictionary the dashboard edits, with
    /// the mishearings learned for them.
    static func vocabulary() -> (terms: [String], misheard: [(heard: String, term: String)]) {
        // `Vocabulary` drops empty and duplicate entries, and mishearings that equal their term.
        let entries = readEntries() ?? []
        let words = entries.compactMap { $0["right"] as? String }
        return (words, entries.compactMap { e in (e["wrong"] as? String).flatMap { w in (e["right"] as? String).map { (w, $0) } } })
    }

    /// The word list as the dashboard shows it, newest first.
    static func words() -> [Word] {
        var seen = Set<String>()
        return (readEntries() ?? []).reversed().compactMap { entry in
            guard let term = entry["right"] as? String, !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            let heard = entry["wrong"] as? String
            return Word(term: term, heard: heard?.lowercased() == term.lowercased() ? nil : heard)
        }
    }

    private static let dictionary = directory.appendingPathComponent("dictionary.json")
    private static let dictionaryWrite = Mutex(())

    /// Empty when there is no file yet; nil when it cannot be parsed, so it is never overwritten.
    private static func readEntries() -> [[String: Any]]? {
        guard let data = FileManager.default.contents(atPath: dictionary.path) else { return [] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    private static func write(_ entries: [[String: Any]]) {
        guard let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted]) else { return }
        replace(dictionary, with: data)
    }

    /// A word the user typed into the list. Unlike `learn`, it wins over what is there: the new spelling
    /// replaces the old one, and a new mishearing joins those already known.
    static func add(_ word: Word) {
        dictionaryWrite.withLock { _ in
            guard let entries = readEntries() else { return }
            let isSame: ([String: Any]) -> Bool = { ($0["right"] as? String)?.lowercased() == word.id }
            var same = entries.filter(isSame).map { $0.merging(["right": word.term]) { $1 } }
            if same.isEmpty || (word.heard != nil && !same.contains { $0["wrong"] as? String == word.heard }) {
                same.append(["right": word.term].merging(word.heard.map { ["wrong": $0] } ?? [:]) { $1 })
            }
            write(entries.filter { !isSame($0) } + same)
        }
    }

    static func forget(_ word: Word) {
        dictionaryWrite.withLock { _ in
            guard let entries = readEntries() else { return }
            write(entries.filter { ($0["right"] as? String)?.lowercased() != word.id })
        }
    }

    /// Adds a learned word to the dictionary unless it is already there in any case, with the
    /// mishearing it was learned from and where it came from when known. Other entries and their
    /// fields are kept as they are; a file that cannot be parsed is left alone.
    static func learn(_ term: String, wrong: String? = nil, source: String? = nil) {
        dictionaryWrite.withLock { _ in
            guard let entries = readEntries() else { return }
            let known = entries.compactMap { $0["right"] as? String }
            guard !known.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) else { return }
            var entry = ["right": term]
            if let wrong { entry["wrong"] = wrong }
            if let source { entry["source"] = source }
            write(entries + [entry])
        }
    }

    private static let seenNamesURL = directory.appendingPathComponent("seen-names.json")
    private static let seenNamesWrite = Mutex(())

    /// Names seen on screen or typed in corrections this past week, newest first.
    static func seenNames() -> [String] {
        guard let data = FileManager.default.contents(atPath: seenNamesURL.path) else { return [] }
        var seen = SeenNames.decode(data)
        seen.prune(now: Date())
        return seen.names
    }

    /// Only names are kept, never the screen text they came from.
    static func see(_ names: [String]) {
        guard !names.isEmpty else { return }
        seenNamesWrite.withLock { _ in
            var seen = FileManager.default.contents(atPath: seenNamesURL.path).map(SeenNames.decode) ?? SeenNames()
            seen.see(names, at: Date())
            if let data = seen.encoded() { replace(seenNamesURL, with: data) }
        }
    }

    /// Written owner-only beside the original, then swapped in, so a reader never sees half a file.
    private static func replace(_ url: URL, with data: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = directory.appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).json")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temp.path, url.path) != 0 { try? fm.removeItem(at: temp) }
    }
}

/// Holds a dictation's text until the one before it has been delivered, so two quick
/// dictations can never land out of order.
struct OrderedInserter: TextInserter {
    let base: any TextInserter
    let previous: Task<Void, Never>?

    func captureTarget() async -> Bool { await base.captureTarget() }

    func insert(_ text: String) async -> InsertOutcome {
        await previous?.value
        return await base.insert(text)
    }
}
