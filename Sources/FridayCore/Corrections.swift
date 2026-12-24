import Foundation

/// Learns words from the user's own fixes: when they retype one dictated word or short phrase as a
/// similar-sounding one or a name, the new form joins the word list.
public enum Corrections {
    static let maxWords = 3
    static let maxLength = 40
    /// Enough surrounding text to find the insert again after edits elsewhere in the field.
    static let anchorLength = 48

    /// The corrected form when the user replaced one word or phrase of `inserted`, which landed between
    /// `before` and `after`; `now` is the field's value later. Nil for an untouched insert, a rewrite,
    /// or text that can no longer be located.
    public static func learned(inserted: String, before: String, after: String, now: String) -> String? {
        guard let edited = locate(before: before, after: after, in: now) else { return nil }
        let old = inserted.split(whereSeparator: \.isWhitespace).map(String.init)
        let new = edited.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let (from, to) = singleReplacement(old, new) else { return nil }
        let dictated = core(from.joined(separator: " ")), corrected = core(to.joined(separator: " "))
        guard !dictated.isEmpty, corrected != dictated, corrected.count <= maxLength,
              corrected.contains(where: \.isLetter), !corrected.contains(where: \.isNewline),
              !TextShape.common.contains(corrected.lowercased()),
              !Faithfulness.functionWords.contains(corrected.lowercased())
        else { return nil }
        let name = to.allSatisfy { $0.first(where: \.isLetter)?.isUppercase == true }
        return name || Faithfulness.isClose(dictated.lowercased(), corrected.lowercased()) ? corrected : nil
    }

    private static func locate(before: String, after: String, in now: String) -> String? {
        let head = String(before.suffix(anchorLength)), tail = String(after.prefix(anchorLength))
        var start = now.startIndex
        if !head.isEmpty {
            guard let r = now.range(of: head),
                  now.range(of: head, range: now.index(after: r.lowerBound) ..< now.endIndex) == nil
            else { return nil }
            start = r.upperBound
        }
        var end = now.endIndex
        if !tail.isEmpty {
            guard let r = now.range(of: tail, range: start ..< now.endIndex) else { return nil }
            end = r.lowerBound
        }
        return String(now[start ..< end])
    }

    /// The one changed stretch, when it replaces 1-3 words with 1-3 words. Text typed after the
    /// insert is ignored; any second change means this was more than a fix.
    private static func singleReplacement(_ old: [String], _ new: [String]) -> ([String], [String])? {
        // Longest common subsequence table, from the end.
        let n = old.count, m = new.count
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = old[i] == new[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var regions: [(from: [String], to: [String])] = []
        var current: (from: [String], to: [String]) = ([], [])
        var i = 0, j = 0
        func close() {
            if !current.from.isEmpty || !current.to.isEmpty { regions.append(current) }
            current = ([], [])
        }
        while i < n || j < m {
            if i < n, j < m, old[i] == new[j] {
                close(); i += 1; j += 1
            } else if j < m, i == n || table[i][j + 1] >= table[i + 1][j] {
                current.to.append(new[j]); j += 1
            } else {
                current.from.append(old[i]); i += 1
            }
        }
        let trailingAppend = current.from.isEmpty && !current.to.isEmpty
        if !trailingAppend { close() }
        guard regions.count == 1, let only = regions.first,
              (1 ... maxWords).contains(only.from.count), (1 ... maxWords).contains(only.to.count)
        else { return nil }
        return only
    }

    private static func core(_ s: String) -> String {
        guard let a = s.firstIndex(where: { $0.isLetter || $0.isNumber }),
              let b = s.lastIndex(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return String(s[a ... b])
    }
}
