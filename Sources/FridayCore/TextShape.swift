import Foundation

/// Makes dictated text read as one piece with what it lands next to: the text already in
/// the field, and the other segments of the same dictation.
public enum TextShape {
    private static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "erm", "hmm", "mm"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?", "…"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}", "»"]
    private static let openers: Set<Character> = ["(", "[", "{", "“", "‘", "«"]
    /// A dictation starting with one of these attaches to the word before it.
    private static let attaching: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "”", "’", "…", "%"]

    /// Fits a dictation to the text just before the cursor. Nil means that text is unknown,
    /// and the dictation goes in as it is.
    public static func fit(_ text: String, after preceding: String?, vocabulary: Vocabulary) -> String {
        guard let preceding, let first = text.first, !first.isWhitespace else { return text }
        let line = preceding.reversed().drop { $0 == " " || $0 == "\t" }
        let atLineStart = line.first.map(\.isNewline) ?? true
        if atLineStart { return capitalized(text) }
        // A list starts on its own line rather than trailing the sentence before it.
        if startsWithListItem(text), text.contains(where: \.isNewline) { return "\n" + text }

        guard let last = preceding.last else { return text }
        // A straight quote opens when nothing but space or an opener comes before it.
        let opening = openers.contains(last)
            || (last == "\"" || last == "'") && preceding.dropLast().last.map { $0.isWhitespace || openers.contains($0) } != false
        let spaced = last.isWhitespace || opening || attaching.contains(first) ? text : " " + text

        if opening { return spaced }
        let end = line.first { !closers.contains($0) }
        if let end, sentenceEnds.contains(end) { return capitalized(spaced) }
        if end == ":" { return spaced }
        return continuing(spaced, vocabulary: vocabulary)
    }

    /// Joins one dictation's segment outputs. A pause is not a sentence end: a segment that
    /// follows one without . ! ? continues its sentence.
    public static func join(_ parts: [String], vocabulary: Vocabulary) -> String {
        var out = ""
        for part in parts where !part.isEmpty {
            out += out.isEmpty ? part : fit(part, after: out, vocabulary: vocabulary)
        }
        return out
    }

    /// For fields that hold one line: "Tasks:\n1. a\n2. b" becomes "Tasks: 1. a 2. b".
    public static func singleLine(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func startsWithListItem(_ text: String) -> Bool {
        let digits = text.prefix(while: \.isNumber)
        return !digits.isEmpty && text.dropFirst(digits.count).hasPrefix(". ")
    }

    /// Words Parakeet capitalizes at a segment start that are never names. Anything else keeps its
    /// capital mid-sentence: a stray capital is a smaller error than a lowercased name.
    static let common: Set<String> = [
        "a", "about", "after", "again", "all", "also", "an", "and", "any", "are", "as", "at", "basically",
        "be", "because", "before", "but", "by", "can", "could", "did", "do", "does", "don't", "each", "even",
        "every", "for", "from", "had", "has", "have", "he", "her", "here", "him", "his", "how", "if", "in",
        "into", "is", "it", "it's", "its", "just", "let's", "like", "maybe", "me", "more", "most", "my", "no",
        "not", "now", "of", "okay", "on", "once", "only", "or", "other", "our", "out", "please", "really",
        "right", "say", "see", "she", "should", "since", "so", "some", "still", "such", "than", "that",
        "that's", "the", "their", "them", "then", "there", "there's", "these", "they", "this", "those",
        "though", "through", "to", "too", "until", "up", "us", "very", "was", "we", "well", "were",
        "what", "what's", "when", "where", "which", "while", "who", "why", "with", "would", "yeah", "yes",
        "yet", "you", "you're", "your",
    ]

    /// Lowercases the first word mid-sentence only when it is a common word that is never a name
    /// and not the start of a vocabulary term. "I" and its contractions are not in the list.
    private static func continuing(_ text: String, vocabulary: Vocabulary) -> String {
        // Only a bare word: a dictation opening with a quote or bracket keeps its case.
        guard let start = text.firstIndex(where: { !$0.isWhitespace }), text[start].isUppercase else { return text }
        let rest = text[start...]
        let word = rest.prefix { $0.isLetter || $0 == "'" || $0 == "’" }
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") { return text }
        guard common.contains(word.lowercased().replacingOccurrences(of: "’", with: "'")) else { return text }
        let lowered = rest.lowercased()
        for term in vocabulary.terms where term.first?.isUppercase == true && lowered.hasPrefix(term.lowercased()) {
            let after = rest.dropFirst(term.count).first
            if after.map({ !$0.isLetter && !$0.isNumber }) ?? true { return text }
        }
        var out = text
        out.replaceSubrange(start ... start, with: text[start].lowercased())
        return out
    }

    private static func capitalized(_ text: String) -> String {
        guard let start = text.firstIndex(where: { $0.isLetter || $0.isNumber }), text[start].isLowercase else {
            return text
        }
        var out = text
        out.replaceSubrange(start ... start, with: text[start].uppercased())
        return out
    }

    /// Drops "um", "uh" and similar sounds with the comma attached to them. Other punctuation
    /// they carried moves to the word before; a sentence they started starts with the next word.
    public static func removeFillers(_ text: String) -> String {
        var kept: [String] = []
        var capitalizeNext = false, removed = false
        for token in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            let word = token.prefix(while: \.isLetter)
            let tail = token.dropFirst(word.count)
            guard fillers.contains(word.lowercased()), !tail.contains(where: { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "-" })
            else {
                kept.append(capitalizeNext ? capitalized(token) : token)
                capitalizeNext = false
                continue
            }
            removed = true
            let startsSentence = kept.last.map { sentenceEnds.contains(lastMark($0) ?? " ") } ?? true
            if startsSentence, word.first?.isUppercase == true { capitalizeNext = true }
            let carried = tail.drop { $0 == "," }
            guard !carried.isEmpty, var previous = kept.popLast() else { continue }
            if previous.last == "," { previous.removeLast() }
            kept.append(previous.last.map(attaching.contains) == true ? previous : previous + carried)
        }
        return removed ? kept.joined(separator: " ") : text
    }

    /// Small words nobody doubles on purpose. Left out are the ones that do double in good English:
    /// "that that", "had had", "it it", "you you", "in in", and emphasis such as "no no" or "very very".
    private static let neverDoubled: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "of", "for", "with", "from", "because", "we", "they", "i",
        "my", "our", "your", "their", "just", "also", "i'm", "it's", "let's", "we're", "they're",
    ]
    /// "If you can you can" and "whatever you do you do" repeat on purpose.
    private static let repeatOpeners: Set<String> = ["if", "what", "whatever", "when", "whenever", "where", "wherever", "who", "whoever", "how", "however"]
    private static let maxStutterWords = 6

    /// Drops the second copy of a small word or a phrase said twice in a row with no pause between:
    /// "I want to I want to thank you". Punctuation between the copies means it was deliberate, and
    /// repeated numbers are left alone.
    public static func removeStutters(_ text: String) -> String {
        var tokens = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        func bare(_ token: String) -> String { token.lowercased().replacingOccurrences(of: "’", with: "'") }
        var words = tokens.map(bare)
        var changed = false, i = 0
        while i < words.count {
            var length = min(maxStutterWords, (words.count - i) / 2)
            while length > 0, !isStutter(words, at: i, length: length) { length -= 1 }
            guard length > 0 else { i += 1; continue }
            // The first copy stays, so its case fits what came before, and takes the second one's punctuation.
            let last = i + length - 1, second = i + 2 * length - 1
            tokens[last] += tokens[second].dropFirst(tokens[last].count)
            words[last] = words[second]
            tokens.removeSubrange(i + length ... second)
            words.removeSubrange(i + length ... second)
            changed = true
        }
        return changed ? tokens.joined(separator: " ") : text
    }

    private static func isStutter(_ words: [String], at i: Int, length: Int) -> Bool {
        let first = words[i ..< i + length]
        // The last word of the second copy may carry the sentence's punctuation; nothing else may.
        let end = words[i + 2 * length - 1]
        guard first.allSatisfy({ $0.allSatisfy { $0.isLetter || $0 == "'" } }),
              first.dropLast() == words[i + length ..< i + 2 * length - 1],
              let last = first.last, end.hasPrefix(last),
              end.dropFirst(last.count).allSatisfy({ ",.;:!?…".contains($0) })
        else { return false }
        if first.contains(where: Faithfulness.isNumber) { return false }
        if length == 1 { return neverDoubled.contains(last) }
        if i > 0, repeatOpeners.contains(words[i - 1]) { return false }
        // "very very very very" is emphasis, not a phrase.
        return Set(first).count > 1
    }

    /// The last character that is not a closing quote or bracket.
    private static func lastMark(_ text: some StringProtocol) -> Character? {
        text.reversed().first { !closers.contains($0) }
    }
}
