import Foundation

/// The user's word list. Matches by spelling distance and Soundex, and hands the cleanup
/// prompt only the few closest candidates per suspicious span.
public struct Vocabulary: Sendable {
    public struct Hint: Sendable, Equatable {
        public var span: String
        public var candidates: [String]
    }

    public let terms: [String]
    private let letters: [[Character]]
    private let codes: [String]
    /// Mishearings learned before, by the exact phrase the transcriber wrote (lowercased).
    private let misheard: [String: String]
    /// The longest phrase looked at: fuzzy matching stops at `maxWindow`, a learned mishearing may be longer.
    private let window: Int

    private static let maxWindow = 3
    private static let maxCandidates = 3
    private static let spellingRatio = 0.25, spellingMinLetters = 4
    private static let soundRatio = 0.4, soundMinLetters = 5

    /// `misheard` pairs a phrase the transcriber wrote with the term the speaker meant. They only
    /// propose the term to cleanup when that exact phrase appears; nothing is replaced on its own.
    public init(terms: [String], misheard: [(heard: String, term: String)] = []) {
        var seen = Set<String>()
        self.terms = terms
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        letters = self.terms.map(Self.lettersOnly)
        codes = letters.map { Self.soundex(String($0)) }
        var pairs: [String: String] = [:]
        for (heard, term) in misheard {
            let key = Self.phrase(heard).lowercased(), right = Self.phrase(term)
            guard !key.isEmpty, !right.isEmpty, key != right.lowercased(), !seen.contains(key) else { continue }
            pairs[key] = pairs[key] ?? right
        }
        self.misheard = pairs
        window = pairs.keys.map { $0.split(separator: " ").count }.reduce(Self.maxWindow, max)
    }

    /// This list plus `extra` terms, with the same learned mishearings: one dictation's on-screen names.
    func adding(_ extra: [String]) -> Vocabulary {
        extra.isEmpty ? self : Vocabulary(terms: terms + extra, misheard: misheard.map { (heard: $0.key, term: $0.value) })
    }

    /// Fixes only the case of exact matches ("supabase" -> "Supabase"); anything fuzzier is the cleanup model's call.
    public func snapCase(_ text: String) -> String {
        guard !terms.isEmpty else { return text }
        let exact = Dictionary(terms.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < words.count {
            for count in stride(from: Self.maxWindow, through: 1, by: -1) where i + count <= words.count {
                let parts = words[i ..< i + count].map(Self.core)
                guard parts.allSatisfy({ !$0.isEmpty }),
                      let term = exact[parts.joined(separator: " ").lowercased()] else { continue }
                let lead = Self.lead(words[i]), trail = Self.trail(words[i + count - 1])
                words.replaceSubrange(i ..< i + count, with: [lead + term + trail])
                break
            }
            i += 1
        }
        return words.joined(separator: " ")
    }

    public func hints(in text: String) -> [Hint] {
        guard !terms.isEmpty else { return [] }
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let exact = Set(terms.map { $0.lowercased() })
        struct Found { var range: Range<Int>; var span: String; var ranked: [(term: String, ratio: Double)] }
        var found: [Found] = []
        for start in words.indices {
            for count in 1 ... window where start + count <= words.count {
                let slice = words[start ..< start + count]
                let parts = slice.map(Self.core)
                guard parts.allSatisfy({ !$0.isEmpty }) else { break }
                // Punctuation inside the window ends a phrase.
                if count > 1, slice.dropLast().contains(where: { !Self.trail($0).isEmpty }) { break }
                let span = parts.joined(separator: " ")
                if exact.contains(span.lowercased()) { continue }
                var ranked: [(term: String, ratio: Double)] = []
                if let term = misheard[span.lowercased()] { ranked.append((term, 0)) }
                let heard = Self.lettersOnly(span)
                let code = Self.soundex(String(heard))
                // The length gap alone is a lower bound on the distance, and rules out most terms for free.
                let limit = count == 1 ? max(Self.spellingRatio, Self.soundRatio) : Self.spellingRatio
                for (k, term) in terms.enumerated() where count <= Self.maxWindow {
                    let longest = max(heard.count, letters[k].count)
                    guard longest > 0, Double(abs(heard.count - letters[k].count)) / Double(longest) <= limit,
                          !Self.swallows(letters[k], heard), !ranked.contains(where: { $0.term == term })
                    else { continue }
                    let ratio = Double(editDistance(heard, letters[k])) / Double(longest)
                    let bySpelling = ratio <= Self.spellingRatio && heard.count >= Self.spellingMinLetters
                    let bySound = count == 1 && code == codes[k] && !code.isEmpty
                        && ratio <= Self.soundRatio && heard.count >= Self.soundMinLetters
                    if bySpelling || bySound { ranked.append((term, ratio)) }
                }
                if !ranked.isEmpty {
                    found.append(Found(range: start ..< start + count, span: span, ranked: ranked.sorted { $0.ratio < $1.ratio }))
                }
            }
        }
        // Closest first, shorter windows on ties; each word belongs to one span.
        found.sort { ($0.ranked[0].ratio, $0.range.count) < ($1.ranked[0].ratio, $1.range.count) }
        var claimed = Set<Int>()
        var kept: [Found] = []
        for f in found where !f.range.contains(where: claimed.contains) {
            claimed.formUnion(f.range)
            kept.append(f)
        }
        return kept.sorted { $0.range.lowerBound < $1.range.lowerBound }
            .map { Hint(span: $0.span, candidates: $0.ranked.prefix(Self.maxCandidates).map(\.term)) }
    }

    // MARK: - Text helpers

    private static func isCore(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    private static func core(_ word: String) -> String {
        guard let a = word.firstIndex(where: isCore), let b = word.lastIndex(where: isCore) else { return "" }
        return String(word[a ... b])
    }

    private static func lead(_ word: String) -> String {
        guard let a = word.firstIndex(where: isCore) else { return word }
        return String(word[..<a])
    }

    private static func trail(_ word: String) -> String {
        guard let b = word.lastIndex(where: isCore) else { return "" }
        return String(word[word.index(after: b)...])
    }

    private static func lettersOnly(_ s: String) -> [Character] { Array(s.lowercased().filter(\.isLetter)) }

    /// Words with their outer punctuation dropped, single-spaced: how `hints` sees a span.
    static func phrase(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).map { core(String($0)) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// True when `heard` sits whole inside a longer term ("friday" in "fridaycore", "flight" in
    /// "testflight"): a real word that is only part of the term, never a mishearing of it.
    private static func swallows(_ term: [Character], _ heard: [Character]) -> Bool {
        heard.count >= 3 && heard.count < term.count && contains(term, heard)
    }

    /// Cleanup edits that would turn a real word into a longer word-list term that contains it.
    /// "test flight" -> "TestFlight" spells the same letters and stays allowed.
    public func isSwallowingEdit(find: String, replace: String) -> Bool {
        let into = Self.lettersOnly(replace), from = Self.lettersOnly(find)
        let kept = Set(replace.split(separator: " ").map { Self.lettersOnly(String($0)) })
        let gone = find.split(separator: " ").map { Self.lettersOnly(String($0)) }.filter { !kept.contains($0) }
        // The edit brings in a term the original lacked, and a word it removes is only part of that term.
        return letters.contains { term in
            Self.contains(into, term) && !Self.contains(from, term) && gone.contains { Self.swallows(term, $0) }
        }
    }

    /// True when an edit brings in a name the speaker did not say: one that sounds nothing like the words
    /// it replaces ("Fable" -> "Vercel"), or a longer one built around a word already right
    /// ("Friday" -> "FridayCore"). `hints` are the matches already found by sound for this text.
    public func isUnfoundedEdit(find: String, replace: String, hints: [Hint]) -> Bool {
        if isSwallowingEdit(find: find, replace: replace) { return true }
        let from = Self.phrase(find).lowercased(), into = Self.phrase(replace).lowercased()
        let heard = from.split(separator: " ").map(String.init)
        let compounds = Self.compounds(in: replace)
        if heard.contains(where: { word in compounds.contains { Self.isGrown($0, from: word) && !Self.sameLetters($0, find) } }) {
            return true
        }
        return terms.contains { term in
            let name = Self.phrase(term).lowercased()
            guard !name.isEmpty, TermReview.occurs(name, in: into), !TermReview.occurs(name, in: from) else { return false }
            let hinted = hints.contains { hint in
                let span = hint.span.lowercased()
                return hint.candidates.contains(term) && (from.contains(span) || span.contains(from))
            }
            return !hinted && !Self.windows(of: heard, upTo: name.split(separator: " ").count + 1)
                .contains { TermReview.soundsClose($0, name) || ($0.count >= 4 && Self.soundex($0) == Self.soundex(name)) }
        }
    }

    /// Lowercased words written with a capital inside, like "FridayCore": names glued from smaller words.
    static func compounds(in text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map { core(String($0)) }
            .filter { $0.dropFirst().contains(where: \.isUppercase) && $0.contains(where: \.isLowercase) }
            .map { $0.lowercased() })
    }

    /// `compound` is `word` with at least three more letters around it.
    static func isGrown(_ compound: String, from word: String) -> Bool {
        word.count >= 3 && compound.count >= word.count + 3 && compound.contains(word)
    }

    private static func sameLetters(_ a: String, _ b: String) -> Bool { lettersOnly(a) == lettersOnly(b) }

    private static func windows(of words: [String], upTo longest: Int) -> [String] {
        words.indices.flatMap { start in
            (1 ... longest).filter { start + $0 <= words.count }.map { words[start ..< start + $0].joined(separator: " ") }
        }
    }

    private static func contains(_ text: [Character], _ part: [Character]) -> Bool {
        part.count <= text.count && (0 ... text.count - part.count).contains { Array(text[$0 ..< $0 + part.count]) == part }
    }

    /// American Soundex; non-ASCII letters are ignored.
    static func soundex(_ s: String) -> String {
        let letters = s.uppercased().unicodeScalars.filter { $0.isASCII && CharacterSet.uppercaseLetters.contains($0) }
        guard let first = letters.first else { return "" }
        func code(_ c: Unicode.Scalar) -> Character? {
            switch c {
            case "B", "F", "P", "V": "1"
            case "C", "G", "J", "K", "Q", "S", "X", "Z": "2"
            case "D", "T": "3"
            case "L": "4"
            case "M", "N": "5"
            case "R": "6"
            default: nil
            }
        }
        var out = String(first)
        var last = code(first)
        for c in letters.dropFirst() {
            if c == "H" || c == "W" { continue }
            let digit = code(c)
            if let digit, digit != last { out.append(digit) }
            last = digit
            if out.count == 4 { break }
        }
        return out.padding(toLength: 4, withPad: "0", startingAt: 0)
    }
}

/// Levenshtein distance between two sequences.
func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var previous = Array(0 ... b.count)
    var current = [Int](repeating: 0, count: b.count + 1)
    for i in 1 ... a.count {
        current[0] = i
        for j in 1 ... b.count {
            current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        swap(&previous, &current)
    }
    return previous[b.count]
}
