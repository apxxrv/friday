import Foundation
import NaturalLanguage

/// What was on screen when the key went down: the app, the text around the cursor, and names seen
/// in the window. It goes only into this dictation's cleanup prompt; only `names` is ever kept.
public struct ScreenContext: Sendable, Equatable {
    public var app: String?
    public var before: String
    public var after: String
    public var names: [String]

    public init(app: String? = nil, before: String = "", after: String = "", names: [String] = []) {
        self.app = app
        self.before = before
        self.after = after
        self.names = names
    }

    var isEmpty: Bool { app == nil && before.isEmpty && after.isEmpty && names.isEmpty }
}

/// One dictation's cleanup inputs beyond the transcript: the screen, and the word list widened by
/// the names seen there, so they can be proposed and pass the guard like word-list terms.
struct DictationContext: Sendable {
    var screen: ScreenContext
    var vocabulary: Vocabulary
}

/// Picks the names out of on-screen text, on the device: people, places and organizations the
/// system tagger finds, tech-style tokens ("TestFlight", "iOS", "gpt-oss-120b"), and short
/// capitalized phrases that are not just a capital at a sentence start.
public enum ScreenNames {
    static let maxNames = 40
    static let maxPhraseWords = 4

    public static func extract(_ texts: [String]) -> [String] {
        let text = texts.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return [] }
        var tech: [String] = [], phrases: [String] = []
        for sentence in sentences(text) { scan(sentence, tech: &tech, phrases: &phrases) }
        var out: [String] = [], keys = Set<String>()
        for name in tagged(text) + tech + phrases {
            let clean = Vocabulary.phrase(name)
            guard isPlausible(clean), keys.insert(clean.lowercased()).inserted else { continue }
            out.append(clean)
        }
        // "Wispr" alone adds nothing once "Wispr Flow" is in.
        let wordLists = out.map { $0.lowercased().split(separator: " ") }
        let kept = out.indices.filter { i in
            !wordLists.indices.contains { j in
                j != i && wordLists[j].count > wordLists[i].count && contains(wordLists[j], wordLists[i])
            }
        }
        return Array(kept.map { out[$0] }.prefix(maxNames))
    }

    private static func tagged(_ text: String) -> [String] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var out: [String] = []
        let kinds: Set<NLTag> = [.personalName, .placeName, .organizationName]
        tagger.enumerateTags(in: text.startIndex ..< text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
            if let tag, kinds.contains(tag) { out.append(String(text[range])) }
            return true
        }
        return out
    }

    /// Lines, and sentences within them, so a capital at a start can be told apart from a name.
    private static func sentences(_ text: String) -> [[Substring]] {
        var out: [[Substring]] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var current: [Substring] = []
            for token in line.split(whereSeparator: \.isWhitespace) {
                current.append(token)
                if let last = token.last, ".!?".contains(last) { out.append(current); current = [] }
            }
            if !current.isEmpty { out.append(current) }
        }
        return out
    }

    private static func scan(_ tokens: [Substring], tech: inout [String], phrases: inout [String]) {
        var run: [String] = [], runStart = 0
        func close() {
            defer { run = [] }
            guard !run.isEmpty else { return }
            var words = run
            // A single capital at a sentence start says nothing; an ordinary first word is just the start.
            if runStart == 0 {
                if words.count == 1 { return }
                if isOrdinary(words[0]) { words.removeFirst() }
            }
            while let first = words.first, isOrdinary(first) { words.removeFirst() }
            while let last = words.last, isOrdinary(last) { words.removeLast() }
            if !words.isEmpty, words.count <= maxPhraseWords { phrases.append(words.joined(separator: " ")) }
        }
        for (i, token) in tokens.enumerated() {
            // Links, paths and addresses are not names.
            if token.contains(where: { "/@\\=".contains($0) }) { close(); continue }
            let word = core(token)
            if isTech(word) { tech.append(word) }
            if let first = word.first, first.isUppercase, word.contains(where: \.isLetter) {
                // An opening quote or bracket starts a new phrase; punctuation after the word ends it.
                if token.first.map({ !$0.isLetter && !$0.isNumber }) == true { close() }
                if run.isEmpty { runStart = i }
                run.append(word)
                if token.last.map({ !$0.isLetter && !$0.isNumber }) == true { close() }
            } else {
                close()
            }
        }
        close()
    }

    /// Mixed case after the first letter ("iOS", "TestFlight") or a digit ("S3", "gpt-oss-120b").
    private static func isTech(_ word: String) -> Bool {
        guard word.count >= 2, word.first?.isLetter == true, word.contains(where: \.isLowercase) || word.contains(where: \.isNumber)
        else { return false }
        return word.contains(where: \.isNumber) || word.dropFirst().contains(where: \.isUppercase)
    }

    private static func isPlausible(_ name: String) -> Bool {
        let words = name.split(separator: " ")
        guard !words.isEmpty, words.count <= maxPhraseWords, name.count <= TermReview.maxTermLength,
              name.contains(where: \.isUppercase) || name.contains(where: \.isNumber),
              name.count >= 2 else { return false }
        return !words.allSatisfy { isOrdinary(String($0)) }
    }

    static func isOrdinary(_ word: String) -> Bool {
        let w = word.lowercased().replacingOccurrences(of: "’", with: "'")
        return TextShape.common.contains(w) || Faithfulness.functionWords.contains(w) || TermReview.everyday.contains(w)
            || interface.contains(w)
    }

    /// Words that start sentences or label buttons and menus, which title case would otherwise turn into names.
    private static let interface: Set<String> = [
        "i", "however", "thanks", "thank", "hi", "hello", "hey", "dear", "yesterday", "tonight", "add", "edit",
        "view", "save", "close", "cancel", "done", "delete", "share", "copy", "paste", "cut", "search", "reply",
        "forward", "settings", "window", "menu", "tab", "tabs", "more", "less", "none", "previous", "submit",
        "sign", "log", "login", "inbox", "draft", "drafts", "sent", "archive", "trash", "untitled", "document",
        "folder", "favorites", "recent", "recents", "general", "channel", "channels", "direct", "threads",
        "thread", "activity", "profile", "account", "notifications", "preferences", "insert", "format", "tools",
        "unread", "mentions", "reactions", "reaction", "attach", "upload", "download", "select", "undo", "redo",
        "welcome", "loading", "error", "warning", "back", "minimize", "zoom", "full", "screen",
        "toolbar", "sidebar", "status", "online", "offline", "away",
    ]

    private static func core(_ token: Substring) -> String {
        guard let a = token.firstIndex(where: { $0.isLetter || $0.isNumber }),
              let b = token.lastIndex(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return String(token[a ... b])
    }

    private static func contains(_ text: [Substring], _ part: [Substring]) -> Bool {
        part.count <= text.count && (0 ... text.count - part.count).contains { Array(text[$0 ..< $0 + part.count]) == part }
    }
}

/// Names seen on screen or typed in hand corrections over the last week, newest first. The term
/// review only learns spellings found here or in the word list.
public struct SeenNames: Sendable, Codable, Equatable {
    public struct Entry: Sendable, Codable, Equatable {
        public var name: String
        public var lastSeen: Date
    }

    public private(set) var entries: [Entry] = []

    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    static let maxEntries = 500

    public init() {}

    public var names: [String] { entries.map(\.name) }

    /// Marks `names` seen at `date`, keeping the newest spelling of each, then drops anything past a
    /// week and the oldest past the cap.
    public mutating func see(_ names: [String], at date: Date) {
        for raw in names {
            let name = Vocabulary.phrase(raw)
            guard !name.isEmpty else { continue }
            entries.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            entries.append(Entry(name: name, lastSeen: date))
        }
        prune(now: date)
    }

    public mutating func prune(now: Date) {
        entries = Array(entries.filter { now.timeIntervalSince($0.lastSeen) < Self.maxAge }
            .sorted { $0.lastSeen > $1.lastSeen }.prefix(Self.maxEntries))
    }

    public static func decode(_ data: Data) -> SeenNames {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var out = SeenNames()
        out.entries = (try? decoder.decode([Entry].self, from: data)) ?? []
        return out
    }

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(entries)
    }
}
