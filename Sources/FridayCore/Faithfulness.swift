import Foundation

/// The deterministic check on a whole-dictation rewrite. A rewrite may fix punctuation, case,
/// fillers, repeats, self-corrections and a few misheard words, and lay out a list. Anything that
/// adds, drops or swaps meaning is rejected, and the dictation keeps its per-sentence edits instead.
public enum Faithfulness {
    public enum Reason: String, Sendable {
        case empty, markup, number, negation, term, substitution, deletion, insertion
        /// Too many grammar words added or dropped.
        case function
    }

    /// Nil when `output` keeps the speaker's words.
    public static func rejection(input: String, output: String, vocabulary: Vocabulary) -> Reason? {
        let a = normalize(input).words
        let (b, markers) = normalize(output)
        if b.isEmpty { return a.isEmpty ? nil : .empty }
        let added = Set(output).subtracting(input)
        if added.contains(where: { markup.contains($0) || ($0.isControl && $0 != "\n") }) { return .markup }

        let ops = align(a, b, spans: termSpans(input, a, vocabulary))
        let n = a.count
        var far = 0, close = 0, function = 0
        var deleted: [Int] = []
        let compounds = Vocabulary.compounds(in: output)
        let termWords = Set(vocabulary.terms.flatMap { normalize($0).words }).subtracting(functionWords)

        for op in ops {
            switch op {
            case .match, .join:
                break
            case let .delete(i):
                deleted.append(i)
            case let .insert(j):
                let y = b[j]
                if isNumber(y) { return .number }
                if negations.contains(y) { return .negation }
                guard functionWords.contains(y) else { return .insertion }
                function += 1
            case let .substitute(i, j):
                let x = a[i], y = b[j]
                if isNumber(x) || isNumber(y) { return .number }
                if negations.contains(x) != negations.contains(y) { return .negation }
                // A word-list term comes in only where the vocabulary matcher proposed it.
                if termWords.contains(y) || (compounds.contains(y) && Vocabulary.isGrown(y, from: x)) { return .term }
                if functionWords.contains(x) && functionWords.contains(y) {
                    function += 1
                } else if isClose(x, y) {
                    close += 1
                } else {
                    far += 1
                }
            case let .term(i, k, j, l):
                let find = a[i ..< i + k].joined(separator: " "), replace = b[j ..< j + l].joined(separator: " ")
                if vocabulary.isSwallowingEdit(find: find, replace: replace) { return .term }
            }
        }

        var remainingMarkers = markers
        let isList = !markers.isEmpty
        var start = 0
        while start < deleted.count {
            var end = start + 1
            while end < deleted.count, deleted[end] == deleted[end - 1] + 1 { end += 1 }
            if let reason = checkDeletion(a, deleted[start], deleted[end - 1] + 1, isList: isList,
                                          markers: &remainingMarkers, function: &function) {
                return reason
            }
            start = end
        }

        if far > cap(n, per: farPer, min: 1) || close > cap(n, per: closePer, min: 2) { return .substitution }
        if function > cap(n, per: functionPer, min: 2) { return .function }
        return nil
    }

    // MARK: - Limits

    /// Parakeet after the rules misses about 1 word in 14, so one free rewrite per 10 words covers real
    /// fixes ("let" -> "send") while a paraphrase, which changes most words, cannot fit.
    static let farPer = 10
    /// Near-spellings ("gonna" -> "going", "like" -> "look") are likelier to be fixes, but each can still
    /// flip meaning, so they get a larger but finite share.
    static let closePer = 5
    /// Small grammar words added or dropped ("which", "the") while joining fragments: about one per
    /// sentence boundary in real dictations.
    static let functionPer = 6
    /// A self-correction replaces a short phrase ("Tuesday, wait, Wednesday"), never a paragraph.
    static let maxCorrectionWords = 8

    private static func cap(_ n: Int, per: Int, min: Int) -> Int { max(min, n / per) }

    // MARK: - Word classes

    private static let markup: Set<Character> = ["*", "#", "`", "_", "~", "<", ">", "|", "[", "]", "{", "}", "\\"]
    static let fillers: Set<String> = [
        "um", "uh", "uhm", "umm", "erm", "er", "ah", "hmm", "mm", "like", "so", "well", "okay", "ok", "oh", "yeah",
        "basically", "actually", "literally",
    ]
    private static let fillerPairs: [[String]] = [["you", "know"], ["i", "mean"]]
    /// Words that carry grammar, not content. Personal pronouns are left out: adding one changes who acts.
    static let functionWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "by",
        "as", "if", "then", "than", "that", "this", "these", "those", "it", "its", "is", "are", "was", "were",
        "be", "been", "am", "do", "does", "did", "have", "has", "had", "will", "would", "can", "could",
        "should", "just", "also", "there", "here", "which", "who", "what", "about", "into", "up", "out",
    ]
    /// Grammar words that may be added but not dropped: dropping one loses an alternative or a contrast.
    private static let kept: Set<String> = ["or", "but"]
    /// Never added, dropped or swapped outside a self-correction: each flips the meaning.
    private static let negations: Set<String> = ["not", "no", "never", "nothing", "nobody", "none", "nor", "neither", "without", "cannot"]
    private static let cues: [[String]] = [
        ["wait"], ["sorry"], ["no"], ["actually"], ["rather"], ["i", "mean"], ["i", "meant"], ["scratch", "that"],
        ["or", "rather"],
    ]
    /// Glue between spoken list items that the numbered layout replaces.
    private static let connectors: Set<String> = ["and", "then", "also", "plus", "next", "finally", "lastly", "after", "that"]

    static func isNumber(_ w: String) -> Bool {
        w.contains(where: \.isNumber) || (EnglishNumbers.isNumberWord(w) && w != "and") || EnglishNumbers.ordinals.contains(w)
    }

    /// Close by spelling, or by sound with a looser spelling bound.
    static func isClose(_ x: String, _ y: String) -> Bool {
        let p = Array(x.filter(\.isLetter)), q = Array(y.filter(\.isLetter))
        let longest = max(p.count, q.count)
        // The length gap is a lower bound on the distance.
        guard longest > 0, Double(abs(p.count - q.count)) / Double(longest) <= 0.6 else { return false }
        let ratio = Double(editDistance(p, q)) / Double(longest)
        return ratio <= 0.4 || (ratio <= 0.6 && Vocabulary.soundex(x) == Vocabulary.soundex(y))
    }

    private static func markerValue(_ w: String) -> Int? {
        let word = w.hasSuffix("ly") ? String(w.dropLast(2)) : w
        return Int(word) ?? EnglishNumbers.value[word] ?? EnglishNumbers.ordinalValue[word]
    }

    // MARK: - Deletions

    /// A run of deleted input words `a[s..<e]` is fine when it is a repeat, a restart, a self-correction,
    /// or made of fillers, stutters, spoken list numbers and (counted) grammar words.
    private static func checkDeletion(
        _ a: [String], _ s: Int, _ e: Int, isList: Bool, markers: inout [Int], function: inout Int
    ) -> Reason? {
        let run = Array(a[s ..< e]), length = e - s
        if length <= 4, (e + length <= a.count && Array(a[e ..< e + length]) == run)
            || (s >= length && Array(a[s - length ..< s]) == run) {
            return nil
        }
        // A restart repeats its opening words: "in the sense in the context".
        if length <= 4, length >= 2, e + 2 <= a.count, Array(a[e ..< e + 2]) == Array(run.prefix(2)) { return nil }
        if isCorrection(run) { return nil }
        var k = s
        while k < e {
            if k + 1 < e, fillerPairs.contains([a[k], a[k + 1]]) { k += 2; continue }
            let w = a[k]
            defer { k += 1 }
            if fillers.contains(w) { continue }
            if (k + 1 < a.count && a[k + 1] == w) || (k > 0 && a[k - 1] == w) { continue }
            // A cut-off word restarted in full: "th the", "individual individually".
            if k + 1 < a.count, a[k + 1].count > w.count, a[k + 1].hasPrefix(w) { continue }
            if let v = markerValue(w), let m = markers.firstIndex(of: v) { markers.remove(at: m); continue }
            if isNumber(w) { return .number }
            if negations.contains(w) { return .negation }
            if isList, connectors.contains(w) { continue }
            guard functionWords.contains(w), !kept.contains(w) else { return .deletion }
            function += 1
        }
        return nil
    }

    /// The run ends in a cue ("wait", "I mean") with the replaced words before it and at most grammar
    /// words or fillers after it.
    private static func isCorrection(_ run: [String]) -> Bool {
        for c in stride(from: run.count - 1, through: 1, by: -1) {
            guard let cue = cues.first(where: { c + $0.count <= run.count && Array(run[c ..< c + $0.count]) == $0 })
            else { continue }
            let after = run[(c + cue.count)...]
            return c <= maxCorrectionWords && after.allSatisfy { fillers.contains($0) || functionWords.contains($0) }
        }
        return false
    }

    // MARK: - Words

    /// Lowercased words with punctuation and list markers stripped and contractions spelled out, plus
    /// the numbers of the list markers.
    static func normalize(_ text: String) -> (words: [String], markers: [Int]) {
        var words: [String] = [], markers: [Int] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var rest = line.drop(while: \.isWhitespace)
            let digits = rest.prefix(while: \.isNumber)
            let afterDigits = rest.dropFirst(digits.count)
            if (1 ... 2).contains(digits.count), let mark = afterDigits.first, mark == "." || mark == ")",
               afterDigits.dropFirst().first?.isWhitespace == true, let v = Int(digits) {
                markers.append(v)
                rest = afterDigits.dropFirst()
            } else if let first = rest.first, first == "-" || first == "•", rest.dropFirst().first?.isWhitespace == true {
                rest = rest.dropFirst()
            }
            let tokens = rest.lowercased().replacingOccurrences(of: "’", with: "'")
                .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            for token in tokens {
                let core = token.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !core.isEmpty { words += expand(core) }
            }
        }
        return (words, markers)
    }

    private static let contractions: [String: [String]] = [
        "can't": ["can", "not"], "won't": ["will", "not"], "ain't": ["is", "not"], "let's": ["let", "us"],
    ]
    private static let suffixes = [("n't", "not"), ("'re", "are"), ("'m", "am"), ("'ll", "will"), ("'ve", "have"), ("'d", "would"), ("'s", "is")]

    /// Both sides are spelled out the same way, so "do not" and "don't" align.
    private static func expand(_ w: String) -> [String] {
        if let fixed = contractions[w] { return fixed }
        for (suffix, full) in suffixes where w.hasSuffix(suffix) && w.count > suffix.count {
            return [String(w.dropLast(suffix.count)), full]
        }
        return [w]
    }

    // MARK: - Alignment

    enum Op: Equatable {
        case match, join
        case delete(Int)
        case insert(Int)
        case substitute(Int, Int)
        /// Input `a[i..<i+k]` became the word-list term `b[j..<j+l]`, as the vocabulary matcher proposed.
        case term(Int, Int, Int, Int)
    }

    /// Input spans the vocabulary matcher flagged, by start position, with their candidates as words.
    private static func termSpans(_ input: String, _ a: [String], _ vocabulary: Vocabulary) -> [Int: [(k: Int, candidates: [[String]])]] {
        var spans: [Int: [(k: Int, candidates: [[String]])]] = [:]
        for hint in vocabulary.hints(in: input) {
            let span = normalize(hint.span).words
            guard !span.isEmpty, span.count <= a.count else { continue }
            let candidates = hint.candidates.map { normalize($0).words }
            for start in 0 ... a.count - span.count where Array(a[start ..< start + span.count]) == span {
                spans[start, default: []].append((span.count, candidates))
            }
        }
        return spans
    }

    /// Cheapest edit path from input to output words. Exact matches are free, joining "code base"
    /// into "codebase" nearly so; a near-spelling substitution costs less than a far one, and a far one
    /// less than a delete plus an insert, so a misheard word shows up as one swap.
    static func align(_ a: [String], _ b: [String], spans: [Int: [(k: Int, candidates: [[String]])]] = [:]) -> [Op] {
        let n = a.count, m = b.count, width = m + 1
        // Every cell compares two words, and long dictations repeat most of them, so each distinct pair is judged once.
        var ids: [String: Int] = [:]
        func id(_ w: String) -> Int { ids[w] ?? { ids[w] = ids.count; return ids.count - 1 }() }
        let aIDs = a.map(id), bIDs = b.map(id)
        let aLengths = a.map(\.count), bLengths = b.map(\.count)
        let aFiller = a.map(fillers.contains)
        let distinct = ids.count
        var closeness = [Bool?](repeating: nil, count: distinct * distinct)
        func close(_ i: Int, _ j: Int) -> Bool {
            let key = aIDs[i] * distinct + bIDs[j]
            if let known = closeness[key] { return known }
            let answer = isClose(a[i], b[j])
            closeness[key] = answer
            return answer
        }
        var cost = [Double](repeating: .infinity, count: (n + 1) * width)
        var back = [(i: Int, j: Int, op: Op)?](repeating: nil, count: (n + 1) * width)
        cost[0] = 0
        func relax(_ i: Int, _ j: Int, _ ni: Int, _ nj: Int, _ c: Double, _ op: Op) {
            let total = cost[i * width + j] + c
            if total < cost[ni * width + nj] {
                cost[ni * width + nj] = total
                back[ni * width + nj] = (i, j, op)
            }
        }
        for i in 0 ... n {
            for j in 0 ... m where cost[i * width + j] < .infinity {
                if i < n { relax(i, j, i + 1, j, aFiller[i] ? 0.4 : 1, .delete(i)) }
                if j < m { relax(i, j, i, j + 1, 1, .insert(j)) }
                guard i < n, j < m else { continue }
                if aIDs[i] == bIDs[j] {
                    relax(i, j, i + 1, j + 1, 0, .match)
                } else {
                    relax(i, j, i + 1, j + 1, close(i, j) ? 1 : 1.6, .substitute(i, j))
                }
                if i + 1 < n, aLengths[i] + aLengths[i + 1] == bLengths[j], a[i] + a[i + 1] == b[j], !isNumber(b[j]) { relax(i, j, i + 2, j + 1, 0.1, .join) }
                if j + 1 < m, bLengths[j] + bLengths[j + 1] == aLengths[i], b[j] + b[j + 1] == a[i], !isNumber(a[i]) { relax(i, j, i + 1, j + 2, 0.1, .join) }
                for span in spans[i] ?? [] where i + span.k <= n {
                    for words in span.candidates where !words.isEmpty && j + words.count <= m
                        && Array(b[j ..< j + words.count]) == words {
                        relax(i, j, i + span.k, j + words.count, 0.3, .term(i, span.k, j, words.count))
                    }
                }
            }
        }
        var ops: [Op] = []
        var i = n, j = m
        while let step = back[i * width + j] {
            ops.append(step.op)
            (i, j) = (step.i, step.j)
        }
        return ops.reversed()
    }
}

extension Character {
    fileprivate var isControl: Bool { unicodeScalars.contains { $0.properties.generalCategory == .control } }
}
