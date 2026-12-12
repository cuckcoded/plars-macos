import Foundation

/// Typst syntax highlighting, after Plars's GtkSourceView language file:
/// markup (the default), code (after `#`, or inside {...} / (...)), and
/// math (between `$`). Modes nest the same way, so `#f[...]` drops back into
/// markup and `#{ [..] }` too.
public enum TypstStyle: String, CaseIterable {
    case comment, heading, strong, emph, raw, rawBlock, listMarker, term, label, ref, url, escape, shorthand
    case hash, keyword, function, string, number, constant, `operator`, math, mathDelim, mathSymbol
}

public struct StyledRange: Equatable {
    public var range: NSRange
    public var style: TypstStyle
    public init(_ range: NSRange, _ style: TypstStyle) { self.range = range; self.style = style }
}

public struct TypstHighlighter {
    private let s: [unichar]
    private var i = 0
    private var out: [StyledRange] = []

    static let keywords: Set<String> = ["let", "set", "show", "if", "else", "for", "in", "while", "break", "continue",
                                        "return", "import", "include", "as", "and", "or", "not", "context"]
    static let constants: Set<String> = ["none", "auto", "true", "false"]
    static let statementKeywords: Set<String> = ["let", "set", "show", "import", "include", "if", "for", "while", "return"]
    static let hashKeywords: Set<String> = ["context", "none", "auto", "true", "false", "break", "continue"]

    /// Styled ranges, outer ones before the ones inside them (apply in order).
    public static func highlight(_ text: String) -> [StyledRange] {
        highlight(text as NSString)
    }

    public static func highlight(_ text: NSString) -> [StyledRange] {
        var buf = [unichar](repeating: 0, count: text.length)
        text.getCharacters(&buf, range: NSRange(location: 0, length: text.length))
        var h = TypstHighlighter(s: buf)
        h.markup(until: nil)
        return h.out
    }

    private init(s: [unichar]) { self.s = s }

    // MARK: character classes

    private func c(_ k: Int) -> unichar? { k >= 0 && k < s.count ? s[k] : nil }
    private var cur: unichar? { c(i) }

    private static func isLetter(_ u: unichar?) -> Bool {
        guard let u else { return false }
        if u < 128 { return (u >= 65 && u <= 90) || (u >= 97 && u <= 122) }
        guard let sc = Unicode.Scalar(u) else { return true } // surrogate halves: letters beyond the BMP
        return CharacterSet.letters.contains(sc)
    }

    private static func isDigit(_ u: unichar?) -> Bool { u.map { $0 >= 48 && $0 <= 57 } ?? false }
    private static func isAlnum(_ u: unichar?) -> Bool {
        guard let u else { return false }
        if u < 128 { return isLetter(u) || isDigit(u) }
        guard let sc = Unicode.Scalar(u) else { return true }
        return CharacterSet.alphanumerics.contains(sc)
    }

    private static func isIdentStart(_ u: unichar?) -> Bool { isLetter(u) || u == 95 }
    private static func isIdentChar(_ u: unichar?) -> Bool { isAlnum(u) || u == 95 || u == 45 }
    private static func isSpace(_ u: unichar?) -> Bool { u.map { $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 } ?? false }
    /// (?<![\p{L}\p{N}_-])
    private func boundaryBefore(_ k: Int) -> Bool { !TypstHighlighter.isIdentChar(c(k - 1)) }

    private func at(_ str: String, _ k: Int? = nil) -> Bool {
        var j = k ?? i
        for u in str.utf16 {
            guard c(j) == u else { return false }
            j += 1
        }
        return true
    }

    private mutating func emit(_ a: Int, _ b: Int, _ st: TypstStyle) {
        if b > a { out.append(StyledRange(NSRange(location: a, length: b - a), st)) }
    }

    private func atLineStart(_ k: Int) -> Bool {
        var j = k - 1
        while j >= 0, s[j] == 32 || s[j] == 9 { j -= 1 }
        return j < 0 || s[j] == 10
    }

    private func identEnd(_ k: Int) -> Int {
        var j = k
        while TypstHighlighter.isIdentChar(c(j)) { j += 1 }
        // identifiers don't end in a hyphen followed by nothing identifier-like
        while j > k + 1, c(j - 1) == 45 { j -= 1 }
        return j
    }

    // MARK: shared

    private mutating func comment() -> Bool {
        if at("//") {
            let a = i
            while let u = cur, u != 10 { i += 1 }
            emit(a, i, .comment)
            return true
        }
        if at("/*") {
            let a = i
            i += 2
            var depth = 1
            while i < s.count, depth > 0 {
                if at("/*") { depth += 1; i += 2 } else if at("*/") { depth -= 1; i += 2 } else { i += 1 }
            }
            emit(a, i, .comment)
            return true
        }
        return false
    }

    private mutating func escape() -> Bool {
        guard cur == 92, i + 1 < s.count else { return false }
        let a = i
        if c(i + 1) == 117, c(i + 2) == 123 { // \u{...}
            var j = i + 3
            while let u = c(j), u != 125, u != 10 { j += 1 }
            if c(j) == 125 { i = j + 1; emit(a, i, .escape); return true }
        }
        i += 2
        emit(a, i, .escape)
        return true
    }

    private mutating func string() -> Bool {
        guard cur == 34 else { return false }
        let a = i
        i += 1
        let outer = out.count
        while let u = cur {
            if u == 92 { _ = escape(); continue }
            if u == 34 { i += 1; break }
            i += 1
        }
        out.insert(StyledRange(NSRange(location: a, length: i - a), .string), at: outer)
        return true
    }

    // MARK: markup

    private mutating func markup(until closer: unichar?) {
        while let u = cur {
            if let closer, u == closer { return }
            if atLineStart(i), lineConstruct() { continue }
            if inline() { continue }
            if u == 91 { // [ keeps brackets balanced
                i += 1
                markup(until: 93)
                if cur == 93 { i += 1 }
                continue
            }
            i += 1
        }
    }

    /// Heading, list marker or term at the start of a line.
    private mutating func lineConstruct() -> Bool {
        let a = i
        var j = i
        while c(j) == 32 || c(j) == 9 { j += 1 }
        // heading
        if c(j) == 61 {
            var k = j
            while c(k) == 61 { k += 1 }
            if TypstHighlighter.isSpace(c(k)) || c(k) == nil {
                let outer = out.count
                i = k
                while let u = cur, u != 10 {
                    if inline() { continue }
                    i += 1
                }
                out.insert(StyledRange(NSRange(location: a, length: i - a), .heading), at: outer)
                return true
            }
        }
        // list marker
        if c(j) == 45 || c(j) == 43 {
            if TypstHighlighter.isSpace(c(j + 1)) {
                emit(a, j + 1, .listMarker)
                i = j + 1
                return true
            }
        }
        if TypstHighlighter.isDigit(c(j)) {
            var k = j
            while TypstHighlighter.isDigit(c(k)) { k += 1 }
            if c(k) == 46, TypstHighlighter.isSpace(c(k + 1)) {
                emit(a, k + 1, .listMarker)
                i = k + 1
                return true
            }
        }
        // term: `/ Term: description`
        if c(j) == 47, TypstHighlighter.isSpace(c(j + 1)), c(j + 1) != 10 {
            var k = j + 2
            while let u = c(k), u != 58, u != 10 { k += 1 }
            if c(k) == 58 {
                emit(j, j + 1, .listMarker)
                emit(j + 2, k, .term)
                emit(k, k + 1, .listMarker)
                i = k + 1
                return true
            }
        }
        return false
    }

    private mutating func inline() -> Bool {
        guard let u = cur else { return false }
        switch u {
        case 104: // h: url
            if at("http://") || at("https://") { return url() }
        case 47: return comment()
        case 92: return escape()
        case 96: return raw()
        case 36: math(); return true
        case 35: return embeddedCode()
        case 42: // *strong*
            if boundaryBefore(i), let n = c(i + 1), !TypstHighlighter.isSpace(n) { return emphasis(42, .strong) }
        case 95: // _emph_
            if boundaryBefore(i), let n = c(i + 1), !TypstHighlighter.isSpace(n) { return emphasis(95, .emph) }
        case 60: return label()
        case 64: return ref()
        case 45: // --- -- -?
            if at("---") { emit(i, i + 3, .shorthand); i += 3; return true }
            if at("--") || at("-?") { emit(i, i + 2, .shorthand); i += 2; return true }
        case 46:
            if at("...") { emit(i, i + 3, .shorthand); i += 3; return true }
        case 126: emit(i, i + 1, .shorthand); i += 1; return true
        default: break
        }
        return false
    }

    private mutating func url() -> Bool {
        let a = i
        let stop: Set<unichar> = [32, 9, 10, 13, 60, 62, 91, 93, 40, 41, 34]
        var j = i
        while let u = c(j), !stop.contains(u) { j += 1 }
        let trailing: Set<unichar> = [46, 44, 59, 58, 33, 63]
        while j > a, trailing.contains(s[j - 1]) { j -= 1 }
        if j - a <= 8 { return false }
        emit(a, j, .url)
        i = j
        return true
    }

    private mutating func raw() -> Bool {
        let a = i
        var n = 0
        while c(i + n) == 96 { n += 1 }
        if n >= 3 {
            var j = i + n
            while TypstHighlighter.isIdentChar(c(j)) || c(j) == 95 { j += 1 }
            // to a fence of the same length
            while j < s.count {
                if c(j) == 96 {
                    var m = 0
                    while c(j + m) == 96 { m += 1 }
                    if m == n { j += m; break }
                    j += m
                    continue
                }
                j += 1
            }
            i = min(j, s.count)
            emit(a, i, .rawBlock)
            return true
        }
        // `inline`
        var j = i + 1
        while let u = c(j), u != 96 { j += 1 }
        if c(j) == 96 {
            i = j + 1
            emit(a, i, .raw)
            return true
        }
        return false
    }

    private mutating func emphasis(_ delim: unichar, _ st: TypstStyle) -> Bool {
        let a = i
        let outer = out.count
        i += 1
        while let u = cur {
            if u == delim {
                if delim == 95, TypstHighlighter.isAlnum(c(i + 1)) { i += 1; continue }
                i += 1
                out.insert(StyledRange(NSRange(location: a, length: i - a), st), at: outer)
                return true
            }
            if u == 93 { break } // a content block ends first
            if inline() { continue }
            i += 1
        }
        out.insert(StyledRange(NSRange(location: a, length: i - a), st), at: outer)
        return true
    }

    private mutating func label() -> Bool {
        var j = i + 1
        while let u = c(j), TypstHighlighter.isAlnum(u) || u == 95 || u == 58 || u == 46 || u == 45 { j += 1 }
        guard j > i + 1, c(j) == 62 else { return false }
        emit(i, j + 1, .label)
        i = j + 1
        return true
    }

    private mutating func ref() -> Bool {
        var j = i + 1
        while let u = c(j), TypstHighlighter.isAlnum(u) || u == 95 || u == 58 || u == 46 || u == 45 { j += 1 }
        while j > i + 1, let u = c(j - 1), u == 58 || u == 46 || u == 45 { j -= 1 }
        guard j > i + 1 else { return false }
        emit(i, j, .ref)
        i = j
        return true
    }

    // MARK: embedded code

    private mutating func embeddedCode() -> Bool {
        let a = i
        let n = c(i + 1)
        if TypstHighlighter.isIdentStart(n) {
            let e = identEnd(i + 1)
            let word = String(utf16CodeUnits: Array(s[(i + 1)..<e]), count: e - i - 1)
            if TypstHighlighter.statementKeywords.contains(word) {
                emit(a, a + 1, .hash)
                emit(a + 1, e, .keyword)
                i = e
                statement()
                return true
            }
            if TypstHighlighter.hashKeywords.contains(word) {
                emit(a, a + 1, .hash)
                emit(a + 1, e, .keyword)
                i = e
                return true
            }
            emit(a, a + 1, .hash)
            emit(a + 1, e, .function)
            i = e
            // a chain of .field, .method(...), (args) and [content]
            while true {
                if cur == 46, TypstHighlighter.isIdentStart(c(i + 1)) {
                    let fe = identEnd(i + 1)
                    if c(fe) == 40 || c(fe) == 91 { emit(i, fe, .function) }
                    i = fe
                } else if cur == 40 {
                    group(40, 41)
                } else if cur == 91 {
                    content()
                } else {
                    break
                }
            }
            return true
        }
        if n == 40 || n == 123 || n == 91 {
            emit(a, a + 1, .hash)
            i += 1
            if n == 40 { group(40, 41) } else if n == 123 { group(123, 125) } else { content() }
            return true
        }
        if n == 34 {
            emit(a, a + 1, .hash)
            i += 1
            _ = string()
            return true
        }
        return false
    }

    /// `#let …` runs to `;`, the end of the line or a line comment.
    private mutating func statement() {
        while let u = cur {
            if u == 59 { i += 1; return }
            if u == 10 || at("//") { return }
            if codeToken(lineComments: false) { continue }
            i += 1
        }
    }

    private mutating func group(_ open: unichar, _ close: unichar) {
        i += 1
        while let u = cur {
            if u == close { i += 1; return }
            if codeToken(lineComments: true) { continue }
            i += 1
        }
    }

    private mutating func content() {
        i += 1
        markup(until: 93)
        if cur == 93 { i += 1 }
    }

    private mutating func codeToken(lineComments: Bool) -> Bool {
        guard let u = cur else { return false }
        if u == 47 && (at("//") ? lineComments : at("/*")) { return comment() }
        if u == 34 { return string() }
        if u == 36 { math(); return true }
        if u == 40 { group(40, 41); return true }
        if u == 123 { group(123, 125); return true }
        if u == 91 { content(); return true }
        if TypstHighlighter.isDigit(u), boundaryBefore(i) {
            let a = i
            while TypstHighlighter.isDigit(cur) { i += 1 }
            if cur == 46, TypstHighlighter.isDigit(c(i + 1)) { i += 1; while TypstHighlighter.isDigit(cur) { i += 1 } }
            if cur == 101 || cur == 69 {
                var j = i + 1
                if c(j) == 43 || c(j) == 45 { j += 1 }
                if TypstHighlighter.isDigit(c(j)) { i = j; while TypstHighlighter.isDigit(cur) { i += 1 } }
            }
            for unit in ["pt", "mm", "cm", "in", "em", "fr", "deg", "rad", "%"] where at(unit) {
                i += unit.utf16.count
                break
            }
            emit(a, i, .number)
            return true
        }
        if TypstHighlighter.isIdentStart(u), boundaryBefore(i) {
            let a = i
            let e = identEnd(i)
            let word = String(utf16CodeUnits: Array(s[a..<e]), count: e - a)
            if TypstHighlighter.keywords.contains(word) { emit(a, e, .keyword) } else if TypstHighlighter.constants.contains(word) { emit(a, e, .constant) } else if c(e) == 40 || c(e) == 91 { emit(a, e, .function) }
            i = e
            return true
        }
        for op in ["=>", "==", "!=", "<=", ">=", "+=", "-=", "*=", "/=", ".."] where at(op) {
            emit(i, i + 2, .operator)
            i += 2
            return true
        }
        if [61, 43, 45, 42, 60, 62, 58, 47].contains(u) {
            emit(i, i + 1, .operator)
            i += 1
            return true
        }
        return false
    }

    // MARK: math

    private mutating func math() {
        let a = i
        let outer = out.count
        emit(i, i + 1, .mathDelim)
        i += 1
        mathBody(close: 36)
        if cur == 36 {
            emit(i, i + 1, .mathDelim)
            i += 1
        }
        out.insert(StyledRange(NSRange(location: a, length: i - a), .math), at: outer)
    }

    private mutating func mathBody(close: unichar) {
        while let u = cur {
            if u == close { return }
            if u == 47, at("//") || at("/*") { _ = comment(); continue }
            if u == 92 { _ = escape(); continue }
            if u == 34 { _ = string(); continue }
            if u == 35, embeddedCode() { continue }
            if u == 40 {
                i += 1
                mathBody(close: 41)
                if cur == 41 { i += 1 }
                continue
            }
            if TypstHighlighter.isLetter(u), boundaryBefore(i) {
                let a = i
                var j = i
                while TypstHighlighter.isAlnum(c(j)) { j += 1 }
                while c(j) == 46, TypstHighlighter.isLetter(c(j + 1)) {
                    j += 1
                    while TypstHighlighter.isLetter(c(j)) { j += 1 }
                }
                if c(j) == 40 { emit(a, j, .function) } else if j - a >= 2 { emit(a, j, .mathSymbol) }
                i = j
                continue
            }
            var matched = false
            for op in [":=", "->", "=>", "<=", ">=", "!="] where at(op) {
                emit(i, i + 2, .operator)
                i += 2
                matched = true
                break
            }
            if matched { continue }
            if [94, 95, 38, 47, 61, 60, 62, 43, 45, 42, 33, 124].contains(u) {
                emit(i, i + 1, .operator)
            }
            i += 1
        }
    }
}
