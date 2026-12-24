import Foundation

/// One fix the model proposes: an exact piece of the transcript and what replaces it.
public struct CleanupEdit: Sendable, Equatable, Codable {
    public var find: String
    public var replace: String

    public init(find: String, replace: String) {
        self.find = find
        self.replace = replace
    }
}

public struct CleanupRequest: Sendable, Equatable {
    public var text: String
    /// The whole word list; identical across a dictation so the provider's prompt cache hits.
    public var wordList: [String]
    /// Suspicious spans in `text` with their few closest word-list candidates.
    public var hints: [Vocabulary.Hint]
    public var screen: ScreenContext

    public init(text: String, wordList: [String], hints: [Vocabulary.Hint], screen: ScreenContext = ScreenContext()) {
        self.text = text
        self.wordList = wordList
        self.hints = hints
        self.screen = screen
    }
}

public protocol CleanupProvider: Sendable {
    /// Edits to apply to `request.text`. The caller enforces the timeout and validates the edits.
    func edits(for request: CleanupRequest) async throws -> [CleanupEdit]
    /// Opens the connection ahead of the first request.
    func prewarm() async
}

public protocol ComposeProvider: Sendable {
    /// The whole dictation so far rewritten as finished text. The caller enforces the timeout and
    /// checks the result with `Faithfulness`.
    func compose(_ request: CleanupRequest) async throws -> String
}

/// Validates and applies edits. A doubtful edit is skipped; when none are left, or together they change
/// too much, the result is nil and the caller keeps the raw text.
public enum EditApplier {
    static let maxFindWords = 5
    static let maxChangeRatio = 0.35
    /// Dropping a filler or two is what cleanup is for, so it never counts against the ratio.
    static let maxFreeDeletionWords = 2

    public static func apply(_ edits: [CleanupEdit], to text: String) -> String? {
        guard !edits.isEmpty else { return text }
        var out = text
        var freeChars = 0, applied = 0
        for edit in edits {
            guard allowed(edit), let range = uniqueWholeWordRange(of: edit.find, in: out) else { continue }
            applied += 1
            out.replaceSubrange(range, with: edit.replace)
            if edit.replace.isEmpty, wordCount(edit.find) <= maxFreeDeletionWords { freeChars += edit.find.count }
        }
        guard applied > 0 else { return nil }
        out = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        // Removing a sentence-opening filler leaves a stray comma and a lowercase start.
        if text.first?.isUppercase == true, out.first == "," || out.first?.isLowercase == true {
            out = String(out.drop { $0 == "," || $0 == " " })
            if let c = out.first { out = c.uppercased() + out.dropFirst() }
        }
        guard !out.isEmpty else { return nil }
        let distance = max(editDistance(Array(text), Array(out)) - freeChars, 0)
        return Double(distance) / Double(max(text.count, out.count)) <= maxChangeRatio ? out : nil
    }

    private static func wordCount(_ s: String) -> Int { s.split(separator: " ").count }

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" }

    /// The one place `find` occurs as whole words; nil if it is absent or ambiguous.
    private static func uniqueWholeWordRange(of find: String, in text: String) -> Range<String.Index>? {
        guard let first = find.first, let last = find.last else { return nil }
        var found: Range<String.Index>?
        var from = text.startIndex
        while let r = text.range(of: find, range: from ..< text.endIndex) {
            from = text.index(after: r.lowerBound)
            if isWordChar(first), let before = text[..<r.lowerBound].last, isWordChar(before) { continue }
            if isWordChar(last), let after = text[r.upperBound...].first, isWordChar(after) { continue }
            if found != nil { return nil }
            found = r
        }
        return found
    }

    /// Number words and digits in the order they appear; an edit may not add, drop, or swap one.
    private static func numberTokens(_ s: String) -> [String] {
        s.lowercased().split { !($0.isLetter || $0.isNumber) }.flatMap { word -> [String] in
            if word.allSatisfy(\.isNumber) { return word.map(String.init) }
            return EnglishNumbers.isNumberWord(String(word)) && word != "and" ? [String(word)] : []
        }
    }

    /// Words only: numbers must not change, and punctuation may be dropped but never added.
    private static func allowed(_ edit: CleanupEdit) -> Bool {
        let findWords = wordCount(edit.find)
        guard !edit.find.isEmpty, edit.find != edit.replace, findWords <= maxFindWords,
              wordCount(edit.replace) <= findWords + 1,
              !edit.replace.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        if edit.find.filter(\.isNumber) != edit.replace.filter(\.isNumber) { return false }
        if numberTokens(edit.find) != numberTokens(edit.replace) { return false }
        let before = edit.find.filter(\.isPunctuation), after = edit.replace.filter(\.isPunctuation)
        var remaining = Array(before)
        for ch in after {
            guard let i = remaining.firstIndex(of: ch) else { return false }
            remaining.remove(at: i)
        }
        return true
    }
}
