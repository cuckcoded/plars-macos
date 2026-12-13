import Foundation

/// A small Markdown reader: CommonMark's blocks and inlines as tinymist
/// writes them for hovers and completion docs, and as Typst Universe
/// READMEs use them (plus GitHub tables, strikethrough and task lists).
public enum Markdown {
    public indirect enum Inline: Equatable {
        case text(String)
        case code(String)
        case emph([Inline])
        case strong([Inline])
        case strike([Inline])
        case link(url: String, title: String?, [Inline])
        case image(src: String, alt: String, title: String?)
        case html(String)
        case softBreak
        case hardBreak
    }

    public enum Align: Equatable { case none, left, center, right }

    public indirect enum Block: Equatable {
        case paragraph([Inline])
        case heading(Int, [Inline])
        case code(info: String, text: String)
        case rule
        case quote([Block])
        case list(start: Int?, tight: Bool, items: [[Block]], tasks: [Bool?])
        case html(String)
        case table(header: [[Inline]], align: [Align], rows: [[[Inline]]])
    }

    // MARK: blocks

    /// How deep quotes, lists, emphasis and links may nest before the rest is
    /// plain text. The text comes from packages (hover docs), so crafted
    /// nesting must not cost quadratic time, nor overflow the stack.
    static let maxDepth = 32

    public static func parse(_ text: String) -> [Block] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\t", with: "    ")
            .components(separatedBy: "\n")
        var p = BlockParser(lines: lines)
        return p.parseBlocks()
    }

    struct BlockParser {
        let lines: [String]
        var i = 0
        var depth = 0

        static func indent(_ s: String) -> Int { s.prefix { $0 == " " }.count }
        static func isBlank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespaces).isEmpty }

        static func fence(_ s: String) -> (Character, Int, String)? {
            let t = s.drop { $0 == " " }
            guard indent(s) < 4, let c = t.first, c == "`" || c == "~" else { return nil }
            let n = t.prefix { $0 == c }.count
            guard n >= 3 else { return nil }
            let info = t.dropFirst(n).trimmingCharacters(in: .whitespaces)
            if c == "`" && info.contains("`") { return nil }
            return (c, n, info)
        }

        static func isRule(_ s: String) -> Bool {
            guard indent(s) < 4 else { return false }
            let t = s.filter { $0 != " " }
            guard t.count >= 3, let c = t.first, c == "-" || c == "*" || c == "_" else { return false }
            return t.allSatisfy { $0 == c }
        }

        static func heading(_ s: String) -> (Int, String)? {
            guard indent(s) < 4 else { return nil }
            let t = s.drop { $0 == " " }
            let n = t.prefix { $0 == "#" }.count
            guard n >= 1, n <= 6 else { return nil }
            let rest = t.dropFirst(n)
            guard rest.isEmpty || rest.first == " " else { return nil }
            var content = rest.trimmingCharacters(in: .whitespaces)
            // closing #s
            if let r = content.range(of: #"\s+#+$"#, options: .regularExpression) { content.removeSubrange(r) } else if content.allSatisfy({ $0 == "#" }) { content = "" }
            return (n, content)
        }

        /// (ordered start, marker width incl. spaces, content)
        static func listItem(_ s: String) -> (Int?, Character, Int, String)? {
            let ind = indent(s)
            guard ind < 4 + 0 else { return nil }
            let t = s.dropFirst(ind)
            if let c = t.first, c == "-" || c == "*" || c == "+" {
                let rest = t.dropFirst()
                if rest.isEmpty { return (nil, c, ind + 2, "") }
                guard rest.first == " " else { return nil }
                let sp = min(4, rest.prefix { $0 == " " }.count)
                return (nil, c, ind + 1 + sp, String(rest.dropFirst(sp)))
            }
            let digits = t.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let after = t.dropFirst(digits.count)
            guard let d = after.first, d == "." || d == ")" else { return nil }
            let rest = after.dropFirst()
            if rest.isEmpty { return (Int(digits), d, ind + digits.count + 2, "") }
            guard rest.first == " " else { return nil }
            let sp = min(4, rest.prefix { $0 == " " }.count)
            return (Int(digits), d, ind + digits.count + 1 + sp, String(rest.dropFirst(sp)))
        }

        static func isHTMLStart(_ s: String) -> Bool {
            let t = s.drop { $0 == " " }
            guard indent(s) < 4, t.hasPrefix("<") else { return false }
            return t.range(of: #"^</?[A-Za-z][A-Za-z0-9-]*(\s|/?>|$)|^<!--"#, options: .regularExpression) != nil
        }

        static func tableCells(_ s: String) -> [String] {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") && !t.hasSuffix("\\|") { t.removeLast() }
            var cells: [String] = []
            var cur = ""
            var prev: Character = " "
            var inCode = false
            for c in t {
                if c == "`" { inCode.toggle() }
                if c == "|" && prev != "\\" && !inCode {
                    cells.append(cur.trimmingCharacters(in: .whitespaces))
                    cur = ""
                } else {
                    cur.append(c)
                }
                prev = c
            }
            cells.append(cur.trimmingCharacters(in: .whitespaces))
            return cells.map { $0.replacingOccurrences(of: "\\|", with: "|") }
        }

        static func tableAlign(_ s: String) -> [Align]? {
            guard s.contains("-"), s.contains("|") || s.contains("-") else { return nil }
            let cells = tableCells(s)
            var out: [Align] = []
            for c in cells {
                let core = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
                guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
                let l = c.hasPrefix(":"), r = c.hasSuffix(":")
                out.append(l && r ? .center : r ? .right : l ? .left : .none)
            }
            return out
        }

        mutating func parseBlocks() -> [Block] {
            if depth >= Markdown.maxDepth {
                let rest = lines[i...].joined(separator: "\n")
                i = lines.count
                return rest.allSatisfy(\.isWhitespace) ? [] : [.paragraph(Markdown.inlines(rest))]
            }
            var out: [Block] = []
            while i < lines.count {
                let line = lines[i]
                if BlockParser.isBlank(line) { i += 1; continue }
                if let (c, n, info) = BlockParser.fence(line) {
                    let ind = BlockParser.indent(line)
                    i += 1
                    var body: [String] = []
                    while i < lines.count {
                        let l = lines[i]
                        let t = l.drop { $0 == " " }
                        if BlockParser.indent(l) < 4, t.prefix(while: { $0 == c }).count >= n, t.drop(while: { $0 == c }).trimmingCharacters(in: .whitespaces).isEmpty {
                            i += 1
                            break
                        }
                        var l2 = Substring(l)
                        var k = 0
                        while k < ind, l2.first == " " { l2 = l2.dropFirst(); k += 1 }
                        body.append(String(l2))
                        i += 1
                    }
                    out.append(.code(info: String(info.split(separator: " ").first ?? ""), text: body.joined(separator: "\n")))
                    continue
                }
                if BlockParser.indent(line) >= 4 {
                    var body: [String] = []
                    while i < lines.count, BlockParser.indent(lines[i]) >= 4 || BlockParser.isBlank(lines[i]) {
                        body.append(String(lines[i].dropFirst(min(4, BlockParser.indent(lines[i])))))
                        i += 1
                    }
                    while body.last.map(BlockParser.isBlank) == true { body.removeLast() }
                    out.append(.code(info: "", text: body.joined(separator: "\n")))
                    continue
                }
                if let (n, content) = BlockParser.heading(line) {
                    out.append(.heading(n, Markdown.inlines(content)))
                    i += 1
                    continue
                }
                if BlockParser.isRule(line) {
                    out.append(.rule)
                    i += 1
                    continue
                }
                if line.drop(while: { $0 == " " }).hasPrefix(">") {
                    var inner: [String] = []
                    while i < lines.count, !BlockParser.isBlank(lines[i]) {
                        var t = Substring(lines[i].drop { $0 == " " })
                        if t.hasPrefix(">") {
                            t = t.dropFirst()
                            if t.first == " " { t = t.dropFirst() }
                        } else if BlockParser.fence(lines[i]) != nil || BlockParser.isRule(lines[i]) || BlockParser.heading(lines[i]) != nil {
                            break
                        }
                        inner.append(String(t))
                        i += 1
                    }
                    var sub = BlockParser(lines: inner)
                    sub.depth = depth + 1
                    out.append(.quote(sub.parseBlocks()))
                    continue
                }
                if let first = BlockParser.listItem(line) {
                    out.append(parseList(first))
                    continue
                }
                if BlockParser.isHTMLStart(line) {
                    var body: [String] = []
                    while i < lines.count, !BlockParser.isBlank(lines[i]) {
                        body.append(lines[i])
                        i += 1
                    }
                    out.append(.html(body.joined(separator: "\n")))
                    continue
                }
                // table: a header row and an alignment row
                if line.contains("|"), i + 1 < lines.count, let align = BlockParser.tableAlign(lines[i + 1]) {
                    let header = BlockParser.tableCells(line)
                    if header.count == align.count {
                        i += 2
                        var rows: [[[Inline]]] = []
                        while i < lines.count, !BlockParser.isBlank(lines[i]), lines[i].contains("|") {
                            var cells = BlockParser.tableCells(lines[i])
                            while cells.count < align.count { cells.append("") }
                            rows.append(cells.prefix(align.count).map { Markdown.inlines($0) })
                            i += 1
                        }
                        out.append(.table(header: header.map { Markdown.inlines($0) }, align: align, rows: rows))
                        continue
                    }
                }
                // paragraph (with setext headings)
                var para: [String] = []
                while i < lines.count {
                    let l = lines[i]
                    if BlockParser.isBlank(l) { break }
                    if !para.isEmpty {
                        let t = l.trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty, t.allSatisfy({ $0 == "=" }) {
                            i += 1
                            out.append(.heading(1, Markdown.inlines(para.joined(separator: "\n"))))
                            para = []
                            break
                        }
                        if !t.isEmpty, t.allSatisfy({ $0 == "-" }) {
                            i += 1
                            out.append(.heading(2, Markdown.inlines(para.joined(separator: "\n"))))
                            para = []
                            break
                        }
                        if BlockParser.fence(l) != nil || BlockParser.heading(l) != nil || BlockParser.isRule(l)
                            || l.drop(while: { $0 == " " }).hasPrefix(">") || BlockParser.isHTMLStart(l) {
                            break
                        }
                        if let li = BlockParser.listItem(l), !li.3.isEmpty, li.0 == nil || li.0 == 1 { break }
                    }
                    para.append(l.trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                if !para.isEmpty {
                    out.append(.paragraph(Markdown.inlines(para.joined(separator: "\n"))))
                }
            }
            return out
        }

        mutating func parseList(_ first: (Int?, Character, Int, String)) -> Block {
            let ordered = first.0 != nil
            let marker = first.1
            var items: [[String]] = []
            var tight = true
            var sawBlankBetween = false
            while i < lines.count {
                guard let li = BlockParser.listItem(lines[i]), (li.0 != nil) == ordered, li.1 == marker else { break }
                if sawBlankBetween { tight = false }
                let width = li.2
                var body = [li.3]
                i += 1
                var blankRun = false
                while i < lines.count {
                    let l = lines[i]
                    if BlockParser.isBlank(l) {
                        blankRun = true
                        body.append("")
                        i += 1
                        continue
                    }
                    if BlockParser.indent(l) >= width {
                        if blankRun { tight = tight && false || tight; blankRun = false; if body.dropLast().contains(where: { !$0.isEmpty }) { tight = false } }
                        body.append(String(l.dropFirst(width)))
                        i += 1
                        continue
                    }
                    if blankRun { break }
                    // lazy continuation of a paragraph
                    if BlockParser.listItem(l) == nil && BlockParser.fence(l) == nil && BlockParser.heading(l) == nil
                        && !BlockParser.isRule(l) && !l.drop(while: { $0 == " " }).hasPrefix(">") {
                        body.append(l.trimmingCharacters(in: .whitespaces))
                        i += 1
                        continue
                    }
                    break
                }
                while body.last == "" { body.removeLast() }
                items.append(body)
                sawBlankBetween = blankRun
                if blankRun, i < lines.count, BlockParser.listItem(lines[i]) == nil { break }
            }
            var tasks: [Bool?] = []
            var parsed: [[Block]] = []
            for var body in items {
                var task: Bool?
                if let f = body.first {
                    if f.hasPrefix("[ ] ") { task = false; body[0] = String(f.dropFirst(4)) } else if f.lowercased().hasPrefix("[x] ") { task = true; body[0] = String(f.dropFirst(4)) }
                }
                tasks.append(task)
                var sub = BlockParser(lines: body)
                sub.depth = depth + 1
                parsed.append(sub.parseBlocks())
            }
            return .list(start: ordered ? first.0 : nil, tight: tight, items: parsed, tasks: tasks)
        }
    }

    // MARK: inlines

    public static func inlines(_ text: String) -> [Inline] { inlines(text, depth: 0) }

    static func inlines(_ text: String, depth: Int) -> [Inline] {
        var p = InlineParser(Array(text), depth: depth)
        return p.parse(until: nil)
    }

    struct InlineParser {
        let c: [Character]
        let depth: Int
        var i = 0

        /// What scanning ahead has found already, so each scan runs once
        /// rather than once per opening delimiter.
        private final class Memo {
            /// backtick run length -> the smallest start with no closing run after it
            var codeFail: [Int: Int] = [:]
            /// "\(delimiter)\(width)" -> the smallest start with no closer after it
            var emphFail: [String: Int] = [:]
            /// "[" -> its "]"
            var brackets: [Int: Int]?
        }
        private let memo = Memo()

        init(_ c: [Character], depth: Int = 0) {
            self.c = c
            self.depth = depth
        }

        static let punct = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

        mutating func parse(until stop: Character?) -> [Inline] {
            if depth >= Markdown.maxDepth { return c.isEmpty ? [] : [.text(String(c))] }
            var out: [Inline] = []
            var text = ""
            func flush() {
                if !text.isEmpty { out.append(.text(text)); text = "" }
            }
            while i < c.count {
                let ch = c[i]
                if let stop, ch == stop { break }
                switch ch {
                case "\\":
                    if i + 1 < c.count, InlineParser.punct.contains(c[i + 1]) {
                        text.append(c[i + 1])
                        i += 2
                    } else if i + 1 < c.count, c[i + 1] == "\n" {
                        flush()
                        out.append(.hardBreak)
                        i += 2
                    } else {
                        text.append(ch)
                        i += 1
                    }
                case "`":
                    let n = run(of: "`", at: i)
                    if let close = findCodeClose(from: i + n, n: n) {
                        flush()
                        var code = String(c[(i + n)..<close]).replacingOccurrences(of: "\n", with: " ")
                        if code.count >= 2, code.first == " ", code.last == " ", !code.allSatisfy({ $0 == " " }) {
                            code = String(code.dropFirst().dropLast())
                        }
                        out.append(.code(code))
                        i = close + n
                    } else {
                        text += String(repeating: "`", count: n)
                        i += n
                    }
                case "*", "_", "~":
                    let n = run(of: ch, at: i)
                    if ch == "~" && n != 2 {
                        text += String(repeating: "~", count: n)
                        i += n
                        continue
                    }
                    let prev: Character? = i > 0 ? c[i - 1] : nil
                    let next: Character? = i + n < c.count ? c[i + n] : nil
                    let leftFlanking = next.map { !$0.isWhitespace } ?? false
                    let intraword = ch == "_" && (prev.map { $0.isLetter || $0.isNumber } ?? false)
                    if leftFlanking, !intraword, let close = findEmphClose(ch, n: min(n, 2) == 2 && n >= 2 ? 2 : 1, from: i + n) {
                        let width = ch == "~" ? 2 : (n >= 2 && closeWidth(close, ch) >= 2 ? 2 : 1)
                        // opening run longer than what we use: keep the rest as text
                        if n > width { text += String(repeating: String(ch), count: n - width) }
                        flush()
                        var sub = InlineParser(Array(c[(i + n)..<close]), depth: depth + 1)
                        let inner = sub.parse(until: nil)
                        if ch == "~" { out.append(.strike(inner)) } else if width == 2 { out.append(.strong(inner)) } else { out.append(.emph(inner)) }
                        i = close + width
                    } else {
                        text += String(repeating: String(ch), count: n)
                        i += n
                    }
                case "!" where i + 1 < c.count && c[i + 1] == "[":
                    if let (label, url, title, end) = linkAt(i + 1) {
                        flush()
                        out.append(.image(src: url, alt: plain(Markdown.inlines(label, depth: depth + 1)), title: title))
                        i = end
                    } else {
                        text.append(ch)
                        i += 1
                    }
                case "[":
                    if let (label, url, title, end) = linkAt(i) {
                        flush()
                        out.append(.link(url: url, title: title, Markdown.inlines(label, depth: depth + 1)))
                        i = end
                    } else {
                        text.append(ch)
                        i += 1
                    }
                case "<":
                    if let end = c[i...].firstIndex(of: ">") {
                        let inner = String(c[(i + 1)..<end])
                        if inner.range(of: #"^[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*$"#, options: .regularExpression) != nil {
                            flush()
                            out.append(.link(url: inner, title: nil, [.text(inner)]))
                            i = end + 1
                            continue
                        }
                        if inner.range(of: #"^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$"#, options: .regularExpression) != nil {
                            flush()
                            out.append(.link(url: "mailto:" + inner, title: nil, [.text(inner)]))
                            i = end + 1
                            continue
                        }
                        if inner.range(of: #"^(/?[A-Za-z][A-Za-z0-9-]*(\s[^<>]*)?/?|!--.*--)$"#, options: [.regularExpression]) != nil {
                            flush()
                            out.append(.html("<" + inner + ">"))
                            i = end + 1
                            continue
                        }
                    }
                    text.append(ch)
                    i += 1
                case "\n":
                    // two trailing spaces make a hard break
                    if text.hasSuffix("  ") {
                        while text.hasSuffix(" ") { text.removeLast() }
                        flush()
                        out.append(.hardBreak)
                    } else {
                        while text.hasSuffix(" ") { text.removeLast() }
                        flush()
                        out.append(.softBreak)
                    }
                    i += 1
                case "&":
                    if let semi = c[i...].prefix(10).firstIndex(of: ";"), let ent = InlineParser.entity(String(c[(i + 1)..<semi])) {
                        text += ent
                        i = semi + 1
                    } else {
                        text.append(ch)
                        i += 1
                    }
                default:
                    text.append(ch)
                    i += 1
                }
            }
            flush()
            return out
        }

        static func entity(_ name: String) -> String? {
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos", "#39", "#x27": return "'"
            case "nbsp": return "\u{a0}"
            case "copy": return "©"
            case "mdash": return "—"
            case "ndash": return "–"
            default:
                if name.hasPrefix("#x") || name.hasPrefix("#X"), let v = UInt32(name.dropFirst(2), radix: 16), let s = Unicode.Scalar(v) { return String(Character(s)) }
                if name.hasPrefix("#"), let v = UInt32(name.dropFirst()), let s = Unicode.Scalar(v) { return String(Character(s)) }
                return nil
            }
        }

        func run(of ch: Character, at j: Int) -> Int {
            var n = 0
            while j + n < c.count, c[j + n] == ch { n += 1 }
            return n
        }

        func closeWidth(_ at: Int, _ ch: Character) -> Int { run(of: ch, at: at) }

        func findCodeClose(from: Int, n: Int) -> Int? {
            if let f = memo.codeFail[n], from >= f { return nil }
            var j = from
            while j < c.count {
                if c[j] == "`" {
                    let m = run(of: "`", at: j)
                    if m == n { return j }
                    j += m
                } else {
                    j += 1
                }
            }
            memo.codeFail[n] = min(from, memo.codeFail[n] ?? from)
            return nil
        }

        func findEmphClose(_ ch: Character, n: Int, from: Int) -> Int? {
            let key = "\(ch)\(n)"
            if let f = memo.emphFail[key], from >= f { return nil }
            if let found = scanEmphClose(ch, n: n, from: from) { return found }
            memo.emphFail[key] = min(from, memo.emphFail[key] ?? from)
            return nil
        }

        private func scanEmphClose(_ ch: Character, n: Int, from: Int) -> Int? {
            var j = from
            while j < c.count {
                if c[j] == "`" {
                    let m = run(of: "`", at: j)
                    if let close = findCodeClose(from: j + m, n: m) { j = close + m; continue }
                    j += m
                    continue
                }
                if c[j] == "\\" { j += 2; continue }
                if c[j] == ch {
                    let m = run(of: ch, at: j)
                    let prev = c[j - 1]
                    let next: Character? = j + m < c.count ? c[j + m] : nil
                    let rightFlanking = !prev.isWhitespace
                    let intraword = ch == "_" && (next.map { $0.isLetter || $0.isNumber } ?? false)
                    if rightFlanking, !intraword, j > from, m >= n {
                        return j + (m - n)
                    }
                    j += m
                    continue
                }
                j += 1
            }
            return nil
        }

        /// `[label](url "title")` at `j`: label, url, title and the index after it.
        /// The "]" matching the "[" at `j`, skipping escapes and code spans;
        /// all pairs are found in one pass the first time.
        func matchingBracket(_ j: Int) -> Int? {
            if memo.brackets == nil {
                var pairs: [Int: Int] = [:]
                var open: [Int] = []
                var k = 0
                while k < c.count {
                    if c[k] == "\\" { k += 2; continue }
                    if c[k] == "`" {
                        let m = run(of: "`", at: k)
                        if let e = findCodeClose(from: k + m, n: m) { k = e + m } else { k += m }
                        continue
                    }
                    if c[k] == "[" {
                        open.append(k)
                    } else if c[k] == "]", let o = open.popLast() {
                        pairs[o] = k
                    }
                    k += 1
                }
                memo.brackets = pairs
            }
            return memo.brackets?[j]
        }

        func linkAt(_ j: Int) -> (String, String, String?, Int)? {
            guard let cl = matchingBracket(j), cl + 1 < c.count, c[cl + 1] == "(" else { return nil }
            var m = cl + 2
            while m < c.count, c[m] == " " { m += 1 }
            var url = ""
            if m < c.count, c[m] == "<" {
                guard let e = c[m...].firstIndex(of: ">") else { return nil }
                url = String(c[(m + 1)..<e])
                m = e + 1
            } else {
                var paren = 0
                while m < c.count, !c[m].isWhitespace {
                    if c[m] == "(" { paren += 1 }
                    if c[m] == ")" {
                        if paren == 0 { break }
                        paren -= 1
                    }
                    url.append(c[m])
                    m += 1
                }
            }
            while m < c.count, c[m] == " " || c[m] == "\n" { m += 1 }
            var title: String?
            if m < c.count, c[m] == "\"" || c[m] == "'" {
                let q = c[m]
                guard let e = c[(m + 1)...].firstIndex(of: q) else { return nil }
                title = String(c[(m + 1)..<e])
                m = e + 1
                while m < c.count, c[m] == " " { m += 1 }
            }
            guard m < c.count, c[m] == ")" else { return nil }
            return (String(c[(j + 1)..<cl]), url, title, m + 1)
        }
    }

    public static func plain(_ ins: [Inline]) -> String {
        ins.map { i -> String in
            switch i {
            case let .text(t), let .code(t), let .html(t): return t
            case let .emph(x), let .strong(x), let .strike(x), let .link(_, _, x): return plain(x)
            case let .image(_, alt, _): return alt
            case .softBreak: return " "
            case .hardBreak: return "\n"
            }
        }.joined()
    }

    // MARK: HTML

    public static func html(_ text: String) -> String {
        render(parse(text))
    }

    static func esc(_ s: String, quotes: Bool = false) -> String {
        var o = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        if quotes { o = o.replacingOccurrences(of: "\"", with: "&quot;") }
        return o
    }

    static func render(_ blocks: [Block], tight: Bool = false) -> String {
        blocks.map { b -> String in
            switch b {
            case let .paragraph(i): return tight ? render(i) + "\n" : "<p>\(render(i))</p>\n"
            case let .heading(n, i):
                let id = plain(i).lowercased().map { $0.isLetter || $0.isNumber ? String($0) : ($0 == " " || $0 == "-" ? "-" : "") }.joined()
                return "<h\(n) id=\"\(esc(id, quotes: true))\">\(render(i))</h\(n)>\n"
            case let .code(info, text):
                let cls = info.isEmpty ? "" : " class=\"language-\(esc(info, quotes: true))\""
                return "<pre><code\(cls)>\(esc(text))\n</code></pre>\n"
            case .rule: return "<hr />\n"
            case let .quote(inner): return "<blockquote>\n\(render(inner))</blockquote>\n"
            case let .list(start, t, items, tasks):
                let tag = start == nil ? "ul" : "ol"
                let st = (start.map { $0 != 1 ? " start=\"\($0)\"" : "" }) ?? ""
                var s = "<\(tag)\(st)>\n"
                for (k, item) in items.enumerated() {
                    var box = ""
                    if let task = tasks[k] { box = "<input type=\"checkbox\" disabled\(task ? " checked" : "") /> " }
                    s += "<li>\(box)\(render(item, tight: t))</li>\n"
                }
                return s + "</\(tag)>\n"
            case let .html(h): return h + "\n"
            case let .table(header, align, rows):
                func attr(_ a: Align) -> String {
                    switch a {
                    case .none: return ""
                    case .left: return " style=\"text-align: left\""
                    case .center: return " style=\"text-align: center\""
                    case .right: return " style=\"text-align: right\""
                    }
                }
                var s = "<table>\n<thead>\n<tr>"
                for (k, h) in header.enumerated() { s += "<th\(attr(align[k]))>\(render(h))</th>" }
                s += "</tr>\n</thead>\n<tbody>\n"
                for r in rows {
                    s += "<tr>"
                    for (k, cell) in r.enumerated() { s += "<td\(attr(align[k]))>\(render(cell))</td>" }
                    s += "</tr>\n"
                }
                return s + "</tbody>\n</table>\n"
            }
        }.joined()
    }

    static func render(_ ins: [Inline]) -> String {
        ins.map { i -> String in
            switch i {
            case let .text(t): return esc(t)
            case let .code(t): return "<code>\(esc(t))</code>"
            case let .emph(x): return "<em>\(render(x))</em>"
            case let .strong(x): return "<strong>\(render(x))</strong>"
            case let .strike(x): return "<del>\(render(x))</del>"
            case let .link(url, title, x):
                let t = title.map { " title=\"\(esc($0, quotes: true))\"" } ?? ""
                return "<a href=\"\(esc(url, quotes: true))\"\(t)>\(render(x))</a>"
            case let .image(src, alt, title):
                let t = title.map { " title=\"\(esc($0, quotes: true))\"" } ?? ""
                return "<img src=\"\(esc(src, quotes: true))\" alt=\"\(esc(alt, quotes: true))\"\(t) />"
            case let .html(h): return h
            case .softBreak: return "\n"
            case .hardBreak: return "<br />\n"
            }
        }.joined()
    }

    // MARK: hover blocks

    /// Styled text for a hover or completion doc.
    public struct Span: Equatable {
        public var text: String
        public var bold = false
        public var italic = false
        public var code = false
        public var strike = false
        public var large = false
        public var link: String?

        public init(text: String, bold: Bool = false, italic: Bool = false, code: Bool = false, strike: Bool = false, large: Bool = false, link: String? = nil) {
            self.text = text
            self.bold = bold
            self.italic = italic
            self.code = code
            self.strike = strike
            self.large = large
            self.link = link
        }

        func sameStyle(_ o: Span) -> Bool {
            bold == o.bold && italic == o.italic && code == o.code && strike == o.strike && large == o.large && link == o.link
        }
    }

    /// A piece of Markdown that gets its own view: styled text, a code block,
    /// or a horizontal rule.
    public enum DocBlock: Equatable {
        case text([Span])
        case code(String)
        case rule
    }

    /// Markdown as tinymist writes it for hovers and completion docs, as blocks.
    /// Docs longer than this are cut: a hover or completion popup has no use
    /// for more, and it bounds the work on text a package wrote.
    public static let maxDocLength = 100_000

    public static func docBlocks(_ md: String) -> [DocBlock] {
        let md = md.utf16.count > maxDocLength ? String(md.prefix(maxDocLength)) + "…" : md
        var out: [DocBlock] = []
        var spans: [Span] = []
        var lists: [Int?] = []
        var style = Span(text: "")

        func plainText() -> String { spans.map(\.text).joined() }
        func push(_ t: String) {
            guard !t.isEmpty else { return }
            var s = style
            s.text = t
            if let last = spans.last, last.sameStyle(s) { spans[spans.count - 1].text += t } else { spans.append(s) }
        }
        func pushPlain(_ t: String) {
            let saved = style
            style = Span(text: "")
            push(t)
            style = saved
        }
        func flush() {
            // trim surrounding whitespace
            while let f = spans.first, f.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { spans.removeFirst() }
            while let l = spans.last, l.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { spans.removeLast() }
            if !spans.isEmpty {
                spans[0].text = String(spans[0].text.drop { $0.isWhitespace })
                let n = spans.count - 1
                while let c = spans[n].text.last, c.isWhitespace { spans[n].text.removeLast() }
                out.append(.text(spans))
            }
            spans = []
        }
        func inl(_ ins: [Inline]) {
            for i in ins {
                let saved = style
                switch i {
                case let .text(t), let .html(t): push(t)
                case let .code(t):
                    style.code = true
                    push(t)
                case let .emph(x): style.italic = true; inl(x)
                case let .strong(x): style.bold = true; inl(x)
                case let .strike(x): style.strike = true; inl(x)
                case let .link(url, _, x): style.link = url; inl(x)
                case let .image(_, alt, _): push(alt)
                case .softBreak: push(" ")
                case .hardBreak: push("\n")
                }
                style = saved
            }
        }
        func blocks(_ bs: [Block], tight: Bool) {
            for b in bs {
                switch b {
                case let .paragraph(i):
                    inl(i)
                    if !tight { pushPlain(lists.isEmpty ? "\n\n" : "\n") }
                case let .heading(n, i):
                    let saved = style
                    if n == 1 { style.large = true; style.bold = true } else { style.bold = true }
                    inl(i)
                    style = saved
                    pushPlain("\n\n")
                case let .code(_, text):
                    flush()
                    // Typst's doc examples: `>>>` lines only run, `<<< ` lines are only shown
                    let shown = text.components(separatedBy: "\n").filter { !$0.hasPrefix(">>>") }
                        .map { $0.hasPrefix("<<< ") ? String($0.dropFirst(4)) : $0 }
                    out.append(.code(shown.joined(separator: "\n")))
                case .rule:
                    flush()
                    out.append(.rule)
                case let .quote(inner): blocks(inner, tight: false)
                case let .list(start, t, items, _):
                    lists.append(start)
                    for item in items {
                        let txt = plainText()
                        if !txt.isEmpty && !txt.hasSuffix("\n") { pushPlain("\n") }
                        pushPlain(String(repeating: "    ", count: max(0, lists.count - 1)))
                        if let n = lists[lists.count - 1] {
                            pushPlain("\(n). ")
                            lists[lists.count - 1] = n + 1
                        } else {
                            pushPlain("• ")
                        }
                        blocks(item, tight: t)
                        if !plainText().hasSuffix("\n") { pushPlain("\n") }
                    }
                    lists.removeLast()
                    if lists.isEmpty { pushPlain("\n") }
                case let .html(h):
                    push(h)
                    pushPlain("\n\n")
                case let .table(header, _, rows):
                    for row in [header] + rows {
                        for (k, cell) in row.enumerated() {
                            if k > 0 { pushPlain("  |  ") }
                            inl(cell)
                        }
                        pushPlain("\n")
                    }
                    pushPlain("\n")
                }
            }
        }
        blocks(parse(md), tight: false)
        flush()
        return out
    }

    /// The spans as Pango-like markup (for tests and plain labels).
    public static func markup(_ spans: [Span]) -> String {
        spans.map { s in
            var t = esc(s.text)
            if s.code { t = "<tt>\(t)</tt>" }
            if s.strike { t = "<s>\(t)</s>" }
            if s.italic { t = "<i>\(t)</i>" }
            if s.large { t = "<span size='large' weight='bold'>\(t)</span>" } else if s.bold { t = "<b>\(t)</b>" }
            if let l = s.link { t = "<a href=\"\(esc(l, quotes: true))\">\(t)</a>" }
            return t
        }.joined()
    }

    /// The same Markdown as one piece of text, code blocks as code spans.
    public static func docSpans(_ md: String) -> [Span] {
        var out: [Span] = []
        for b in docBlocks(md) {
            switch b {
            case let .text(s):
                if !out.isEmpty { out.append(Span(text: "\n\n")) }
                out += s
            case let .code(c):
                if !out.isEmpty { out.append(Span(text: "\n\n")) }
                out.append(Span(text: c, code: true))
            case .rule: break
            }
        }
        return out
    }
}
