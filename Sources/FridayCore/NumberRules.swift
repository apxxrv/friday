import Foundation

/// Spoken numbers to digits, guarded by a round trip: a span is rewritten only if the
/// digits read back as the same words. Unguarded rules once turned "two thousand four
/// hundred dollars" into "$200400"; a wrong digit is worse than a spelled-out number.
public enum NumberRules {
    public struct Converter: Sendable {
        /// Returns the input unchanged when it cannot convert.
        public var toWritten: @Sendable (String) -> String
        public var toSpoken: @Sendable (String) -> String

        public init(toWritten: @escaping @Sendable (String) -> String, toSpoken: @escaping @Sendable (String) -> String) {
            self.toWritten = toWritten
            self.toSpoken = toSpoken
        }

        public static let english = Converter(toWritten: EnglishNumbers.written, toSpoken: EnglishNumbers.spoken)
    }

    private struct Token {
        var lead: String
        var words: [String]
        var trail: String
        var raw: String
    }

    private typealias Hit = (text: String, end: Int)

    private static let digitWords: [String: Character] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
    ]
    private static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december",
    ]
    private static let timeLeaders: Set<String> = ["at", "by", "around", "until", "before", "after", "from", "to"]
    private static let meridiem: Set<String> = ["am", "pm", "a.m", "p.m"]
    /// Spoken minutes that read as part of a clock time, mapped to their value.
    private static let timeMinutes: [String: Int] = {
        var map = ["oh five": 5]
        for m in stride(from: 10, through: 55, by: 5) { map[EnglishNumbers.words(m)] = m }
        return map
    }()

    public static func normalize(_ text: String, using converter: Converter = .english) -> String {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true).map { tokenize(String($0)) }
        var out: [String] = []
        var i = 0
        while i < tokens.count {
            if let hit = time(tokens, i) ?? ordinalDate(tokens, i) ?? digitRun(tokens, i) {
                out.append(hit.text); i = hit.end; continue
            }
            guard isNumberToken(tokens[i]), tokens[i].words != ["and"] else {
                out.append(tokens[i].raw); i += 1; continue
            }
            var j = i
            while j + 1 < tokens.count, joins(tokens[j], tokens[j + 1]) { j += 1 }
            // "and" only joins numbers; it never starts or ends a run.
            while tokens[j].words == ["and"] { j -= 1 }
            // "fifty and three" is not "fifty three"; leave both numbers as spoken.
            if let next = orphanedAnd(tokens, i, j) {
                out.append(contentsOf: tokens[i ..< next].map(\.raw)); i = next; continue
            }
            // "two point five" and "the twenty first" are not cardinals; leave them to the words.
            let afterPoint = i > 0 && tokens[i - 1].words.last == "point"
            let beforeWord = j + 1 < tokens.count ? tokens[j + 1].words.first : nil
            if beforeWord == "point", let hit = decimal(tokens, i, j, using: converter) {
                out.append(hit.text); i = hit.end; continue
            }
            if afterPoint || beforeWord == "point" || beforeWord.map(EnglishNumbers.ordinals.contains) == true {
                out.append(contentsOf: tokens[i ... j].map(\.raw)); i = j + 1; continue
            }
            var end = j + 1
            var unit: String?
            if end < tokens.count, tokens[end].lead.isEmpty, tokens[j].trail.isEmpty,
               tokens[end].words.count == 1, ["dollars", "dollar", "percent"].contains(tokens[end].words[0]) {
                unit = tokens[end].words[0]
                end += 1
            }
            let last = unit == nil ? tokens[j] : tokens[end - 1]
            let spoken = tokens[i ... j].flatMap(\.words) + (unit.map { [$0] } ?? [])
            if let written = convert(spoken, hasUnit: unit != nil, using: converter) {
                out.append(tokens[i].lead + written + last.trail)
            } else {
                out.append(contentsOf: tokens[i ..< end].map(\.raw))
            }
            i = end
        }
        return out.joined(separator: " ")
    }

    private static func convert(_ spoken: [String], hasUnit: Bool, using converter: Converter) -> String? {
        // A lone small number reads better as a word.
        if !hasUnit, spoken.count == 1, EnglishNumbers.smallWords.contains(spoken[0]) { return nil }
        return roundTrip(spoken, using: converter)
    }

    private static func roundTrip(_ spoken: [String], using converter: Converter) -> String? {
        let words = spoken.joined(separator: " ")
        let written = converter.toWritten(words)
        guard written != words, written.contains(where: \.isNumber) else { return nil }
        let back = converter.toSpoken(written)
        return comparable(back) == comparable(words) ? written : nil
    }

    /// Drops the filler the reverse direction adds or omits, so "four hundred and fifty" matches.
    private static func comparable(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter }.map(String.init).filter { $0 != "and" && $0 != "a" }
    }

    /// Whether `next` continues the number that `current` ends. "and" joins only after "hundred" or a
    /// scale word; a comma joins only after a scale word ("two thousand, four hundred").
    private static func joins(_ current: Token, _ next: Token) -> Bool {
        guard next.lead.isEmpty, isNumberToken(next) else { return false }
        let last = current.words.last
        let big = last == "hundred" || EnglishNumbers.scales.contains { $0.word == last }
        if next.words == ["and"] { return current.trail.isEmpty && big }
        if current.trail.isEmpty { return true }
        return current.trail == "," && big && last != "hundred"
    }

    // MARK: Extra spoken forms. Each returns the replacement text and the index after the tokens it used.

    /// "three thirty" to "3:30", only when a preposition before or a.m./p.m. after says it is a time.
    private static func time(_ t: [Token], _ i: Int) -> Hit? {
        guard t[i].words.count == 1, t[i].trail.isEmpty, let hour = EnglishNumbers.value[t[i].words[0]], (1 ... 12).contains(hour)
        else { return nil }
        var k = i + 1
        var minute: [String] = []
        while k < t.count, t[k].lead.isEmpty, t[k].words == ["oh"] || (isNumberToken(t[k]) && t[k].words != ["and"]) {
            minute += t[k].words; k += 1
            if !t[k - 1].trail.isEmpty { break }
        }
        guard let mm = timeMinutes[minute.joined(separator: " ")] else { return nil }
        let leader = i > 0 && t[i - 1].trail.isEmpty && t[i - 1].words.count == 1 && timeLeaders.contains(t[i - 1].words[0])
        let marker = k < t.count && t[k].lead.isEmpty && t[k - 1].trail.isEmpty && meridiem.contains(t[k].words.joined())
        guard leader || marker else { return nil }
        return (t[i].lead + "\(hour):" + (mm < 10 ? "0" : "") + "\(mm)" + t[k - 1].trail, k)
    }

    /// "October seventh" and "the twenty first of March" to "October 7th" and "the 21st of March".
    private static func ordinalDate(_ t: [Token], _ i: Int) -> Hit? {
        for len in [2, 1] where i + len <= t.count {
            let span = t[i ..< i + len]
            guard span.dropLast().allSatisfy({ $0.trail.isEmpty }), span.dropFirst().allSatisfy({ $0.lead.isEmpty }),
                  let n = EnglishNumbers.ordinalValue[span.flatMap(\.words).joined(separator: " ")] else { continue }
            let last = t[i + len - 1]
            let afterMonth = i > 0 && t[i - 1].trail.isEmpty && isMonth(t[i - 1])
            let beforeMonth = last.trail.isEmpty && i + len + 1 < t.count && t[i + len].words == ["of"]
                && t[i + len].lead.isEmpty && t[i + len].trail.isEmpty && isMonth(t[i + len + 1])
            if afterMonth || beforeMonth { return (t[i].lead + EnglishNumbers.suffixed(n) + last.trail, i + len) }
        }
        return nil
    }

    /// "may" and "march" are also ordinary words, so they count as months only when capitalized.
    private static func isMonth(_ t: Token) -> Bool {
        guard t.words.count == 1, months.contains(t.words[0]) else { return false }
        return !["may", "march"].contains(t.words[0]) || t.raw.first(where: \.isLetter)?.isUppercase == true
    }

    /// Runs of single digits: ten is a phone number, seven a local one, four or more plain digits,
    /// and "four oh four" a code. Two or three digits otherwise stay words.
    private static func digitRun(_ t: [Token], _ i: Int) -> Hit? {
        var k = i
        var digits = ""
        while k < t.count, t[k].words.count == 1, let d = digitWords[t[k].words[0]], k == i || (t[k].lead.isEmpty && t[k - 1].trail.isEmpty) {
            digits.append(d); k += 1
        }
        let n = k - i
        guard n >= 3 else { return nil }
        if i > 0, t[i - 1].words.last == "point" { return nil }
        // "one two three hundred" is a number, not a digit run.
        if k < t.count, t[k - 1].trail.isEmpty, t[k].lead.isEmpty, isNumberToken(t[k]), t[k].words != ["and"] { return nil }
        let isCode = n == 3 && t[i + 1].words == ["oh"] && t[i].words != ["oh"] && t[i + 2].words != ["oh"]
        guard n >= 4 || isCode else { return nil }
        if n == 10 { digits.insert("-", at: digits.index(digits.startIndex, offsetBy: 6)); digits.insert("-", at: digits.index(digits.startIndex, offsetBy: 3)) }
        if n == 7 { digits.insert("-", at: digits.index(digits.startIndex, offsetBy: 3)) }
        return (t[i].lead + digits + t[k - 1].trail, k)
    }

    /// "two point five percent" to "2.5%": a whole number, "point", then one to three single digits.
    private static func decimal(_ t: [Token], _ i: Int, _ j: Int, using converter: Converter) -> Hit? {
        guard t[j].trail.isEmpty, t[j + 1].lead.isEmpty, t[j + 1].trail.isEmpty,
              let whole = roundTrip(t[i ... j].flatMap(\.words), using: converter) else { return nil }
        var k = j + 2
        var digits = ""
        while k < t.count, digits.count < 3, t[k].words.count == 1, let d = digitWords[t[k].words[0]],
              t[k].lead.isEmpty, t[k - 1].trail.isEmpty || k == j + 2 {
            digits.append(d); k += 1
        }
        guard !digits.isEmpty else { return nil }
        // A fourth digit means this is not a short decimal.
        if k < t.count, t[k - 1].trail.isEmpty, t[k].lead.isEmpty, isNumberToken(t[k]) || t[k].words == ["oh"] { return nil }
        var percent = false
        if k < t.count, t[k - 1].trail.isEmpty, t[k].lead.isEmpty, t[k].words == ["percent"] { percent = true; k += 1 }
        return (t[i].lead + whole + "." + digits + (percent ? "%" : "") + t[k - 1].trail, k)
    }

    /// For "fifty and three", or a big number that a dropped word split in two ("three thousand four
    /// and fifty" for 3,450): the index after the number that follows the "and", else nil. Both stay
    /// words, since any digits would be a guess.
    private static func orphanedAnd(_ t: [Token], _ i: Int, _ j: Int) -> Int? {
        guard j + 2 < t.count, t[j].trail.isEmpty, let last = t[j].words.last, let v = EnglishNumbers.value[last],
              t[j + 1].words == ["and"], t[j + 1].lead.isEmpty, t[j + 1].trail.isEmpty,
              t[j + 2].lead.isEmpty, isNumberToken(t[j + 2]), t[j + 2].words != ["and"],
              let first = t[j + 2].words.first, let fv = EnglishNumbers.value[first] else { return nil }
        let scaled = t[i ... j].contains { $0.words.contains { ["hundred", "thousand", "million", "billion"].contains($0) } }
        guard scaled || (v >= 20 && v % 10 == 0 && (1 ... 9).contains(fv)) else { return nil }
        var k = j + 2
        while k + 1 < t.count, joins(t[k], t[k + 1]) { k += 1 }
        return k + 1
    }

    private static func isNumberToken(_ t: Token) -> Bool {
        !t.words.isEmpty && t.words.allSatisfy(EnglishNumbers.isNumberWord)
    }

    private static func tokenize(_ raw: String) -> Token {
        let isCore: (Character) -> Bool = { $0.isLetter || $0 == "-" || $0 == "'" }
        guard let first = raw.firstIndex(where: isCore), let last = raw.lastIndex(where: isCore) else {
            return Token(lead: "", words: [], trail: "", raw: raw)
        }
        let core = String(raw[first ... last]).lowercased()
        return Token(
            lead: String(raw[..<first]), words: core.split(separator: "-").map(String.init),
            trail: String(raw[raw.index(after: last)...]), raw: raw
        )
    }
}

/// English cardinals up to the billions. The parser is permissive on purpose: the round
/// trip in `NumberRules` rejects anything it reads wrongly.
enum EnglishNumbers {
    static let ones = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
    static let scales: [(word: String, value: Int)] = [("billion", 1_000_000_000), ("million", 1_000_000), ("thousand", 1000)]
    static let smallWords: Set<String> = Set(ones[0 ... 10])

    static let value: [String: Int] = {
        var map: [String: Int] = [:]
        for (i, w) in ones.enumerated() { map[w] = i }
        for (i, w) in tens.enumerated() where i >= 2 { map[w] = i * 10 }
        return map
    }()

    static func isNumberWord(_ w: String) -> Bool {
        value[w] != nil || w == "hundred" || w == "and" || scales.contains { $0.word == w }
    }

    static let ordinalOnes = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh",
        "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth",
    ]
    static let ordinals = Set(ordinalOnes + [
        "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth", "eightieth", "ninetieth",
        "hundredth", "thousandth", "millionth", "billionth",
    ])
    /// Day-of-month ordinals, "first" to "thirty first", mapped to their number. Built from the number
    /// so reading one back always gives the same words.
    static let ordinalValue: [String: Int] = {
        func spoken(_ n: Int) -> String {
            if n < 20 { return ordinalOnes[n - 1] }
            if n == 20 || n == 30 { return tens[n / 10].dropLast() + "ieth" }
            return tens[n / 10] + " " + ordinalOnes[n % 10 - 1]
        }
        return Dictionary(uniqueKeysWithValues: (1 ... 31).map { (spoken($0), $0) })
    }()

    static func suffixed(_ n: Int) -> String {
        let suffix = (11 ... 13).contains(n) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(suffix)"
    }

    /// Numbers above this stay as words; they are almost never meant as digits.
    static let maxValue = 1_000_000_000_000

    static func written(_ spoken: String) -> String {
        var words = spoken.lowercased().split(separator: " ").map(String.init)
        var prefix = "", suffix = ""
        if let unit = words.last, unit == "dollars" || unit == "dollar" { prefix = "$"; words.removeLast() }
        else if words.last == "percent" { suffix = "%"; words.removeLast() }
        guard let n = parse(words) else { return spoken }
        // A year-like "two thousand twenty five" has no comma; with a unit or an "and" it reads as a quantity.
        if (2000 ... 2099).contains(n), prefix.isEmpty, suffix.isEmpty, !words.contains("and") { return String(n) }
        return prefix + grouped(n) + suffix
    }

    static func spoken(_ written: String) -> String {
        var text = written
        var unit = ""
        if text.hasPrefix("$") { text.removeFirst(); unit = " dollars" }
        else if text.hasSuffix("%") { text.removeLast(); unit = " percent" }
        guard let n = Int(text.replacingOccurrences(of: ",", with: "")) else { return written }
        return words(n) + unit
    }

    /// Nil for anything that is not a number, overflows, or is above `maxValue`.
    static func parse(_ words: [String]) -> Int? {
        var total = 0, current = 0, sawNumber = false
        for w in words {
            if w == "and" { continue }
            sawNumber = true
            if let v = value[w] { current += v }
            else if w == "hundred" {
                let (product, overflow) = max(current, 1).multipliedReportingOverflow(by: 100)
                if overflow { return nil }
                current = product
            } else if let scale = scales.first(where: { $0.word == w }) {
                let (product, mulOverflow) = max(current, 1).multipliedReportingOverflow(by: scale.value)
                let (sum, addOverflow) = total.addingReportingOverflow(product)
                if mulOverflow || addOverflow { return nil }
                total = sum
                current = 0
            } else { return nil }
            if total > maxValue || current > maxValue { return nil }
        }
        guard sawNumber else { return nil }
        let (n, overflow) = total.addingReportingOverflow(current)
        return overflow || n > maxValue ? nil : n
    }

    static func words(_ n: Int) -> String {
        if n < 20 { return ones[n] }
        if n < 100 { return tens[n / 10] + (n % 10 == 0 ? "" : " " + ones[n % 10]) }
        if n < 1000 { return ones[n / 100] + " hundred" + (n % 100 == 0 ? "" : " " + words(n % 100)) }
        for scale in scales where n >= scale.value {
            let rest = n % scale.value
            return words(n / scale.value) + " " + scale.word + (rest == 0 ? "" : " " + words(rest))
        }
        return String(n)
    }

    static func grouped(_ n: Int) -> String {
        let digits = String(n)
        guard n >= 1000 else { return digits }
        var out = ""
        for (i, ch) in digits.reversed().enumerated() {
            if i > 0, i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return String(out.reversed())
    }
}
