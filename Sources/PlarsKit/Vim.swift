import Foundation

/// Vim emulation for the editor, the counterpart of GtkSourceView's Vim
/// input method that Plars turns on with the Vim keymap: normal, insert,
/// replace, visual and visual-line modes, counts, registers, operators with
/// motions and text objects, `.` repeat, search and a `:` command bar.
///
/// Keys come in as strings: a typed character ("a", "$"), or a name in angle
/// brackets ("<Esc>", "<CR>", "<BS>", "<Del>", "<Tab>", "<Left>", "<C-r>").
/// `handle` returns false for keys the text view should handle itself
/// (typing in insert mode).
public final class VimEngine {
    public enum Mode: Equatable { case normal, insert, replace, visual, visualLine, command }

    public private(set) var mode: Mode = .normal
    public let model: EditorModel
    /// `:w`
    public var onWrite: (() -> Void)?
    /// `:q` (true when forced with `!`)
    public var onQuit: ((Bool) -> Void)?
    /// Other `:` commands; return false when unknown.
    public var onCommand: ((String) -> Bool)?
    /// The command bar's text changed.
    public var onStatus: ((String) -> Void)?
    public var onModeChange: ((Mode) -> Void)?

    public private(set) var status = ""
    private var message: String?
    private var pending: [String] = []
    private var registers: [Character: (text: String, linewise: Bool)] = [:]
    private var anchor = 0
    private var vcursor = 0
    private var lastVisual: (anchor: Int, cursor: Int, linewise: Bool)?
    private var column: Int?
    private var lastFind: (kind: String, char: String)?
    private var lastSearch: (pattern: String, forward: Bool)?
    private var cmdKind = ":"
    private var cmdline = ""
    private var cmdReturn: Mode = .normal
    private var lastChange: [String] = []
    private var recording: [String]?
    private var insertKeys: [String] = []
    private var insertRepeat = 1
    private var replaying = false
    private var settingSelection = false

    public init(model: EditorModel) {
        self.model = model
    }

    private var text: NSString { model.host?.text ?? "" }
    private var length: Int { text.length }

    /// Whether the caret is drawn as a block.
    public var blockCursor: Bool { mode == .normal || mode == .visual || mode == .visualLine || mode == .replace }

    // MARK: entry points

    public func reset() {
        pending = []
        recording = nil
        setMode(.normal)
        let p = clampNormal(model.primary.ins)
        setCursor(p)
        updateStatus()
    }

    /// The selection changed by other means (a click, a drag).
    public func selectionChanged(ins: Int, bound: Int) {
        guard !settingSelection else { return }
        switch mode {
        case .normal:
            if ins != bound {
                anchor = bound
                vcursor = ins > bound ? max(bound, ins - 1) : ins
                setMode(.visual)
                updateStatus()
            }
        case .visual, .visualLine:
            if ins == bound {
                setMode(.normal)
                updateStatus()
            } else {
                anchor = bound
                vcursor = ins > bound ? max(bound, ins - 1) : ins
            }
        default: break
        }
    }

    @discardableResult
    public func handle(_ key: String) -> Bool {
        message = nil
        defer { updateStatus() }
        switch mode {
        case .insert: return insertKey(key)
        case .replace: return replaceKey(key)
        case .command: commandKey(key); return true
        case .normal, .visual, .visualLine:
            pending.append(key)
            run()
            return true
        }
    }

    // MARK: positions

    private func ch(_ p: Int) -> unichar? { p >= 0 && p < length ? text.character(at: p) : nil }
    private func lineStart(_ p: Int) -> Int {
        var i = min(max(0, p), length)
        while i > 0, text.character(at: i - 1) != 10 { i -= 1 }
        return i
    }
    private func lineEnd(_ p: Int) -> Int {
        var i = min(max(0, p), length)
        while i < length, text.character(at: i) != 10 { i += 1 }
        return i
    }
    private func lineNumber(_ p: Int) -> Int { model.lineOf(min(max(0, p), length)) }
    private func lineCount() -> Int { model.lineCount }
    private func startOfLine(_ n: Int) -> Int { model.lineStart(max(0, min(n, lineCount() - 1))) }
    private func firstNonBlank(_ p: Int) -> Int {
        var i = lineStart(p)
        while let c = ch(i), c == 32 || c == 9 { i += 1 }
        return i
    }
    private func next(_ p: Int) -> Int {
        guard p < length else { return length }
        return NSMaxRange(text.rangeOfComposedCharacterSequence(at: p))
    }
    private func prev(_ p: Int) -> Int {
        guard p > 0 else { return 0 }
        return text.rangeOfComposedCharacterSequence(at: p - 1).location
    }
    private func clampNormal(_ p: Int) -> Int {
        let p = min(max(0, p), length)
        let ls = lineStart(p), le = lineEnd(p)
        if p >= le && le > ls { return prev(le) }
        return p
    }
    private func cursor() -> Int {
        switch mode {
        case .visual, .visualLine: return vcursor
        default: return model.primary.ins
        }
    }

    private func setCursor(_ p: Int) {
        settingSelection = true
        model.clearCarets()
        model.setPrimary(p, p)
        settingSelection = false
    }

    private func showVisual() {
        let s = min(anchor, vcursor), e = max(anchor, vcursor)
        settingSelection = true
        model.clearCarets()
        if mode == .visualLine {
            let a = lineStart(s), b = min(length, lineEnd(e) + 1)
            if vcursor >= anchor { model.setPrimary(b, a) } else { model.setPrimary(a, b) }
        } else {
            let end = min(length, next(e))
            if vcursor >= anchor { model.setPrimary(end, s) } else { model.setPrimary(s, end) }
        }
        settingSelection = false
        model.host?.scrollToCaret()
    }

    private func setMode(_ m: Mode) {
        guard m != mode else { return }
        if mode == .visual || mode == .visualLine { lastVisual = (anchor, vcursor, mode == .visualLine) }
        mode = m
        onModeChange?(m)
    }

    private func updateStatus() {
        let s: String
        if mode == .command {
            s = cmdKind + cmdline
        } else if let message {
            s = message
        } else if !pending.isEmpty {
            s = pending.joined()
        } else {
            switch mode {
            case .insert: s = "-- INSERT --"
            case .replace: s = "-- REPLACE --"
            case .visual: s = "-- VISUAL --"
            case .visualLine: s = "-- VISUAL LINE --"
            default: s = ""
            }
        }
        if s != status {
            status = s
            onStatus?(s)
        }
    }

    // MARK: character classes

    /// 0 blank, 1 word, 2 punctuation; big words: 0 blank, 1 anything else.
    private func cls(_ p: Int, _ big: Bool) -> Int {
        guard let c = ch(p) else { return 0 }
        if c == 32 || c == 9 || c == 10 || c == 13 { return 0 }
        if big { return 1 }
        return EditorModel.isWordChar(c) ? 1 : 2
    }

    private func wordForward(_ p: Int, _ big: Bool) -> Int {
        var i = p
        if i >= length { return length }
        let c0 = cls(i, big)
        if c0 != 0 { while i < length, cls(i, big) == c0 { i += 1 } }
        while i < length, cls(i, big) == 0 {
            if ch(i) == 10 {
                i += 1
                if ch(i) == 10 { return i }
                continue
            }
            i += 1
        }
        return i
    }

    private func wordEndForward(_ p: Int, _ big: Bool) -> Int {
        var i = p + 1
        while i < length, cls(i, big) == 0 { i += 1 }
        if i >= length { return max(0, length - 1) }
        let c = cls(i, big)
        while i + 1 < length, cls(i + 1, big) == c { i += 1 }
        return i
    }

    private func wordBackward(_ p: Int, _ big: Bool) -> Int {
        var i = p - 1
        while i > 0, cls(i, big) == 0 {
            if ch(i) == 10, ch(i - 1) == 10 { return i }
            i -= 1
        }
        if i <= 0 { return 0 }
        let c = cls(i, big)
        while i > 0, cls(i - 1, big) == c { i -= 1 }
        return i
    }

    private func wordEndBackward(_ p: Int, _ big: Bool) -> Int {
        var i = p
        let c0 = cls(i, big)
        if c0 != 0 { while i > 0, cls(i, big) == c0 { i -= 1 } }
        while i > 0, cls(i, big) == 0 { i -= 1 }
        return max(0, i)
    }

    // MARK: key parsing

    private struct Keys {
        let keys: [String]
        var i = 0
        mutating func next() -> String? {
            guard i < keys.count else { return nil }
            i += 1
            return keys[i - 1]
        }
        var peek: String? { i < keys.count ? keys[i] : nil }
        mutating func count() -> Int? {
            var n: Int?
            while let k = peek, k.count == 1, let d = Int(k), !(n == nil && d == 0) {
                n = (n ?? 0) * 10 + d
                i += 1
            }
            return n
        }
    }

    private enum Kind { case exclusive, inclusive, linewise }
    private enum Parsed<T> { case more, invalid, ok(T) }

    private struct Target {
        var pos: Int
        var kind: Kind
        var keepColumn = false
        var jump = false
    }

    /// A motion from `p`, repeated `n` times.
    private func motion(_ key: String, _ k: inout Keys, from p: Int, count: Int?, op: String?) -> Parsed<Target> {
        let n = max(1, count ?? 1)
        switch key {
        case "h", "<Left>", "<BS>":
            var q = p
            for _ in 0..<n where q > lineStart(p) { q = prev(q) }
            return .ok(Target(pos: q, kind: .exclusive))
        case "l", "<Right>", " ":
            var q = p
            let le = lineEnd(p)
            for _ in 0..<n where q < le { q = next(q) }
            if op == nil, mode == .normal, q >= le { q = clampNormal(le) }
            return .ok(Target(pos: q, kind: .exclusive))
        case "j", "k", "<Down>", "<Up>", "<C-n>", "<C-p>", "<C-d>", "<C-u>", "<C-f>", "<C-b>":
            let page = max(2, model.host?.pageLines ?? 20)
            let step: Int
            switch key {
            case "j", "<Down>", "<C-n>": step = n
            case "k", "<Up>", "<C-p>": step = -n
            case "<C-d>": step = page / 2
            case "<C-u>": step = -page / 2
            case "<C-f>": step = page
            default: step = -page
            }
            let line = lineNumber(p) + step
            if (line < 0 || line >= lineCount()) && op != nil && key.count == 1 { return .invalid }
            let target = startOfLine(line)
            let col = column ?? (p - lineStart(p))
            let le = lineEnd(target)
            var q = min(target + col, le)
            if op == nil, mode == .normal { q = clampNormal(q) }
            return .ok(Target(pos: q, kind: .linewise, keepColumn: true))
        case "+", "<CR>", "-", "_":
            let delta = key == "-" ? -n : key == "_" ? n - 1 : n
            let line = lineNumber(p) + delta
            if line < 0 || line >= lineCount() { return .invalid }
            return .ok(Target(pos: firstNonBlank(startOfLine(line)), kind: .linewise))
        case "0", "<Home>": return .ok(Target(pos: lineStart(p), kind: .exclusive))
        case "^": return .ok(Target(pos: firstNonBlank(p), kind: .exclusive))
        case "$", "<End>":
            var q = p
            for _ in 1..<n { q = min(length, lineEnd(q) + 1) }
            let le = lineEnd(q)
            column = Int.max
            if op != nil { return .ok(Target(pos: max(lineStart(q), prev(le)), kind: le > lineStart(q) ? .inclusive : .exclusive, keepColumn: true)) }
            return .ok(Target(pos: clampNormal(le), kind: .inclusive, keepColumn: true))
        case "w", "W", "b", "B", "e", "E":
            let big = key == "W" || key == "B" || key == "E"
            var q = p
            for i in 0..<n {
                switch key {
                case "w", "W":
                    // cw on a word changes to its end, like ce
                    if op == "c", cls(q, big) != 0 {
                        var e = q
                        let c = cls(q, big)
                        while e + 1 < length, cls(e + 1, big) == c { e += 1 }
                        if i == n - 1 { return .ok(Target(pos: e, kind: .inclusive)) }
                        q = e + 1
                        continue
                    }
                    let nq = wordForward(q, big)
                    // dw at the end of a line stops there
                    if op != nil, i == n - 1, lineNumber(nq) > lineNumber(q) {
                        q = max(lineEnd(q) == q ? q : lineEnd(q), q)
                        if q == p, lineEnd(p) == p { q = nq }
                    } else {
                        q = nq
                    }
                case "b", "B": q = wordBackward(q, big)
                default: q = wordEndForward(q, big)
                }
            }
            return .ok(Target(pos: key.lowercased() == "e" ? min(q, max(0, length - 1)) : q, kind: key.lowercased() == "e" ? .inclusive : .exclusive))
        case "G":
            let line = count.map { $0 - 1 } ?? lineCount() - 1
            return .ok(Target(pos: firstNonBlank(startOfLine(line)), kind: .linewise, jump: true))
        case "g":
            guard let k2 = k.next() else { return .more }
            switch k2 {
            case "g":
                let line = (count ?? 1) - 1
                return .ok(Target(pos: firstNonBlank(startOfLine(line)), kind: .linewise, jump: true))
            case "e", "E":
                var q = p
                for _ in 0..<n { q = wordEndBackward(q, k2 == "E") }
                return .ok(Target(pos: q, kind: .inclusive))
            case "_":
                var q = lineEnd(startOfLine(lineNumber(p) + n - 1))
                while q > lineStart(q), let c = ch(q - 1), c == 32 || c == 9 { q -= 1 }
                return .ok(Target(pos: max(lineStart(q), prev(q)), kind: .inclusive))
            case "0": return .ok(Target(pos: lineStart(p), kind: .exclusive))
            case "j", "k":
                return motion(k2, &k, from: p, count: count, op: op)
            default: return .invalid
            }
        case "f", "F", "t", "T":
            guard let c = k.next() else { return .more }
            guard c.utf16.count >= 1, !c.hasPrefix("<") || c == "<" else { return .invalid }
            lastFind = (key, c)
            return find(key, c, from: p, count: n)
        case ";", ",":
            guard let (kind, c) = lastFind else { return .invalid }
            var kk = kind
            if key == "," {
                kk = ["f": "F", "F": "f", "t": "T", "T": "t"][kind]!
            }
            return find(kk, c, from: p, count: n, repeated: true)
        case "%":
            if let count {
                let line = max(0, min(lineCount() - 1, (count * lineCount() + 99) / 100 - 1))
                return .ok(Target(pos: firstNonBlank(startOfLine(line)), kind: .linewise, jump: true))
            }
            var i = p
            let le = lineEnd(p)
            while i < le, let c = ch(i), ![40, 41, 91, 93, 123, 125].contains(c) { i += 1 }
            guard i < le, let j = EditorModel.matchingBracket(text, i) else { return .invalid }
            return .ok(Target(pos: j, kind: .inclusive, jump: true))
        case "{", "}":
            var line = lineNumber(p)
            for _ in 0..<n {
                let dir = key == "}" ? 1 : -1
                line += dir
                while line > 0 && line < lineCount() - 1 && !isBlankLine(line) { line += dir }
                line = max(0, min(lineCount() - 1, line))
            }
            var q = startOfLine(line)
            if key == "}" && line == lineCount() - 1 && !isBlankLine(line) { q = op == nil ? clampNormal(length) : length }
            return .ok(Target(pos: q, kind: .exclusive, jump: true))
        case "n", "N", "*", "#":
            let forward: Bool
            let pattern: String
            if key == "*" || key == "#" {
                guard let w = model.wordAt(min(p, max(0, length - 1))) ?? model.wordAt(p) else { return .invalid }
                pattern = "\\<" + text.substring(with: w) + "\\>"
                forward = key == "*"
                lastSearch = (pattern, forward)
            } else {
                guard let s = lastSearch else { message = "E35: No previous regular expression"; return .invalid }
                pattern = s.pattern
                forward = key == "n" ? s.forward : !s.forward
            }
            var q = p
            for _ in 0..<n {
                guard let r = search(pattern, from: q, forward: forward) else { return .invalid }
                q = r
            }
            return .ok(Target(pos: q, kind: .exclusive, jump: true))
        case "H", "M", "L":
            return .invalid
        default:
            return .invalid
        }
    }

    private func isBlankLine(_ line: Int) -> Bool {
        let s = startOfLine(line)
        return lineEnd(s) == s
    }

    private func find(_ kind: String, _ c: String, from p: Int, count: Int, repeated: Bool = false) -> Parsed<Target> {
        let target = Array(c.utf16)
        guard !target.isEmpty else { return .invalid }
        let ls = lineStart(p), le = lineEnd(p)
        var q = p
        for _ in 0..<count {
            var i = q
            let forward = kind == "f" || kind == "t"
            // a repeated t/T starts past the character it stopped before
            if repeated && (kind == "t" || kind == "T") { i += forward ? 1 : -1 }
            var found: Int?
            if forward {
                i += 1
                while i + target.count <= le {
                    if (0..<target.count).allSatisfy({ text.character(at: i + $0) == target[$0] }) { found = i; break }
                    i += 1
                }
            } else {
                i -= 1
                while i >= ls {
                    if i + target.count <= le, (0..<target.count).allSatisfy({ text.character(at: i + $0) == target[$0] }) { found = i; break }
                    i -= 1
                }
            }
            guard let f = found else { return .invalid }
            q = f
        }
        switch kind {
        case "f": return .ok(Target(pos: q, kind: .inclusive))
        case "F": return .ok(Target(pos: q, kind: .exclusive))
        case "t": return .ok(Target(pos: prev(q), kind: .inclusive))
        default: return .ok(Target(pos: next(q), kind: .exclusive))
        }
    }

    // MARK: search

    /// Vim's (magic) pattern syntax in ICU's: `\(`, `\|`, `\+` are the
    /// special ones and their bare forms literal; `\<` `\>` are word bounds;
    /// `\c` / `\C` turn case sensitivity off / on.
    static func icuPattern(_ pattern: String) -> (String, caseInsensitive: Bool) {
        var out = ""
        var ci = false
        var it = Array(pattern)
        var i = 0
        while i < it.count {
            let c = it[i]
            if c == "\\", i + 1 < it.count {
                let n = it[i + 1]
                i += 2
                switch n {
                case "(", ")", "|", "{", "}", "+", "?": out.append(n)
                case "=": out.append("?")
                case "<", ">": out += "\\b"
                case "c": ci = true
                case "C": ci = false
                default: out.append("\\"); out.append(n)
                }
                continue
            }
            if "()|{}+?".contains(c) { out.append("\\") }
            out.append(c)
            i += 1
        }
        it = []
        return (out, ci)
    }

    private func regex(_ pattern: String) -> NSRegularExpression? {
        let (p, ci) = VimEngine.icuPattern(pattern)
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if ci { opts.insert(.caseInsensitive) }
        return try? NSRegularExpression(pattern: p, options: opts)
    }

    private func search(_ pattern: String, from p: Int, forward: Bool) -> Int? {
        guard let re = regex(pattern) else { message = "E486: Pattern not found: \(pattern)"; return nil }
        let all = re.matches(in: text as String, range: NSRange(location: 0, length: length)).map(\.range.location)
        guard !all.isEmpty else { message = "E486: Pattern not found: \(pattern)"; return nil }
        if forward {
            if let f = all.first(where: { $0 > p }) { return f }
            message = "search hit BOTTOM, continuing at TOP"
            return all.first
        }
        if let b = all.last(where: { $0 < p }) { return b }
        message = "search hit TOP, continuing at BOTTOM"
        return all.last
    }

    // MARK: text objects

    private func textObject(_ kind: String, _ c: String, at p: Int, count: Int) -> NSRange? {
        let inner = kind == "i"
        switch c {
        case "w", "W":
            let big = c == "W"
            guard p < length else { return nil }
            var s = p, e = p
            let k = cls(p, big)
            if k == 0 && ch(p) == 10 { return nil }
            let same = { (i: Int) in self.cls(i, big) == k && self.ch(i) != 10 }
            while s > lineStart(p), same(s - 1) { s -= 1 }
            while e < length, same(e) { e += 1 }
            if !inner {
                if k != 0 {
                    var e2 = e
                    while e2 < lineEnd(p), cls(e2, big) == 0 { e2 += 1 }
                    if e2 > e { e = e2 } else {
                        while s > lineStart(p), cls(s - 1, big) == 0 { s -= 1 }
                    }
                } else {
                    let c2 = cls(e, big)
                    while e < length, cls(e, big) == c2, ch(e) != 10 { e += 1 }
                }
            }
            for _ in 1..<max(1, count) {
                let n2 = inner ? e : wordForward(e, big)
                guard n2 < length else { break }
                var e2 = n2
                let k2 = cls(n2, big)
                while e2 < length, cls(e2, big) == k2, ch(e2) != 10 { e2 += 1 }
                e = e2
            }
            return NSRange(location: s, length: e - s)
        case "\"", "'", "`":
            let q = c.utf16.first!
            let ls = lineStart(p), le = lineEnd(p)
            var quotes: [Int] = []
            var i = ls
            while i < le {
                if text.character(at: i) == 92 { i += 2; continue }
                if text.character(at: i) == q { quotes.append(i) }
                i += 1
            }
            var pair: (Int, Int)?
            var j = 0
            while j + 1 < quotes.count {
                if quotes[j] <= p && p <= quotes[j + 1] { pair = (quotes[j], quotes[j + 1]); break }
                j += 2
            }
            if pair == nil, let first = quotes.firstIndex(where: { $0 > p }), first + 1 < quotes.count {
                pair = (quotes[first], quotes[first + 1])
            }
            guard let (a, b) = pair else { return nil }
            if inner { return NSRange(location: a + 1, length: b - a - 1) }
            var e = b + 1
            while e < le, let cc = ch(e), cc == 32 || cc == 9 { e += 1 }
            return NSRange(location: a, length: e - a)
        case "(", ")", "b", "[", "]", "{", "}", "B", "<", ">":
            let open: unichar, close: unichar
            switch c {
            case "(", ")", "b": (open, close) = (40, 41)
            case "[", "]": (open, close) = (91, 93)
            case "<", ">": (open, close) = (60, 62)
            default: (open, close) = (123, 125)
            }
            var s = p
            var found: (Int, Int)?
            for _ in 0..<max(1, count) {
                guard let o = enclosingOpen(open, close, before: s, at: found == nil ? p : s) else { return found.map { pairRange($0, inner) } ?? nil }
                guard let e = matching(open, close, from: o) else { return nil }
                found = (o, e)
                s = o
            }
            return found.map { pairRange($0, inner) }
        case "p":
            var a = lineNumber(p), b = a
            let blank = isBlankLine(a)
            while a > 0, isBlankLine(a - 1) == blank { a -= 1 }
            while b < lineCount() - 1, isBlankLine(b + 1) == blank { b += 1 }
            if !inner { while b < lineCount() - 1, isBlankLine(b + 1) != blank { b += 1 } }
            let s = startOfLine(a), e = min(length, lineEnd(startOfLine(b)) + 1)
            return NSRange(location: s, length: e - s)
        default:
            return nil
        }
    }

    private func pairRange(_ r: (Int, Int), _ inner: Bool) -> NSRange {
        guard inner else { return NSRange(location: r.0, length: r.1 + 1 - r.0) }
        var s = r.0 + 1, e = r.1
        // a block on lines of its own: the lines inside
        if ch(s) == 10, firstNonBlank(e) == e, lineStart(e) > s {
            s += 1
            e = lineStart(e)
        }
        return NSRange(location: s, length: max(0, e - s))
    }

    private func enclosingOpen(_ open: unichar, _ close: unichar, before s: Int, at p: Int) -> Int? {
        if s == p {
            if ch(p) == open { return p }
            if ch(p) == close { return matchingBack(open, close, from: p) }
        }
        var depth = 0
        var i = s
        while i > 0 {
            i -= 1
            let c = text.character(at: i)
            if c == close { depth += 1 } else if c == open {
                if depth == 0 { return i }
                depth -= 1
            }
        }
        return nil
    }

    private func matching(_ open: unichar, _ close: unichar, from o: Int) -> Int? {
        var depth = 0
        var i = o
        while i < length {
            let c = text.character(at: i)
            if c == open { depth += 1 } else if c == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private func matchingBack(_ open: unichar, _ close: unichar, from e: Int) -> Int? {
        var depth = 0
        var i = e
        while i >= 0 {
            let c = text.character(at: i)
            if c == close { depth += 1 } else if c == open {
                depth -= 1
                if depth == 0 { return i }
            }
            i -= 1
        }
        return nil
    }

    // MARK: the command loop

    private func run() {
        var k = Keys(keys: pending)
        let result: Parsed<Bool>
        if mode == .normal { result = normal(&k) } else { result = visual(&k) }
        switch result {
        case .more: return
        case .invalid:
            pending = []
            if mode == .normal, model.primary.ins != model.primary.bound { setCursor(clampNormal(model.primary.ins)) }
        case let .ok(isChange):
            if isChange && !replaying {
                if mode == .insert || mode == .replace {
                    recording = pending
                } else {
                    lastChange = pending
                }
            }
            pending = []
        }
    }

    private func readRegister(_ k: inout Keys) -> Parsed<Character?> {
        guard k.peek == "\"" else { return .ok(nil) }
        _ = k.next()
        guard let r = k.next() else { return .more }
        guard let c = r.first, r.count == 1 else { return .invalid }
        return .ok(c)
    }

    private func normal(_ k: inout Keys) -> Parsed<Bool> {
        var reg: Character?
        switch readRegister(&k) {
        case .more: return .more
        case .invalid: return .invalid
        case let .ok(r): reg = r
        }
        let count = k.count()
        if reg == nil {
            switch readRegister(&k) {
            case .more: return .more
            case .invalid: return .invalid
            case let .ok(r): reg = r
            }
        }
        guard let key = k.next() else { return .more }
        let p = model.primary.ins
        let n = max(1, count ?? 1)

        switch key {
        case "<Esc>", "<C-[>", "<C-c>":
            return .ok(false)
        case "i", "a", "I", "A", "o", "O":
            insertRepeat = n
            switch key {
            case "a": if p < lineEnd(p) { setCursor(next(p)) }
            case "I": setCursor(firstNonBlank(p))
            case "A": setCursor(lineEnd(p))
            case "o", "O":
                insertRepeat = 1
                let indent = text.substring(with: NSRange(location: lineStart(p), length: firstNonBlank(p) - lineStart(p)))
                if key == "o" {
                    let at = lineEnd(p)
                    model.edit { model.replace(NSRange(location: at, length: 0), "\n" + indent) }
                    setCursor(at + 1 + (indent as NSString).length)
                } else {
                    let at = lineStart(p)
                    model.edit { model.replace(NSRange(location: at, length: 0), indent + "\n") }
                    setCursor(at + (indent as NSString).length)
                }
            default: break
            }
            enterInsert()
            return .ok(true)
        case "R":
            enterInsert(.replace)
            return .ok(true)
        case "v", "V":
            anchor = p
            vcursor = p
            setMode(key == "v" ? .visual : .visualLine)
            showVisual()
            return .ok(false)
        case ":":
            startCommand(":", from: .normal)
            return .ok(false)
        case "/", "?":
            startCommand(key, from: .normal)
            return .ok(false)
        case "u", "<C-r>":
            // a text view selects what an undo brings back: that is no visual selection
            settingSelection = true
            for _ in 0..<n { if key == "u" { model.host?.undo() } else { model.host?.redo() } }
            settingSelection = false
            setMode(.normal)
            setCursor(clampNormal(min(model.primary.ins, model.primary.bound)))
            return .ok(false)
        case ".":
            repeatLast(count: count)
            return .ok(false)
        case "x", "X", "<Del>", "s", "S", "C", "D", "Y":
            let map: [String: [String]] = ["x": ["d", "l"], "<Del>": ["d", "l"], "X": ["d", "h"], "s": ["c", "l"],
                                           "S": ["c", "c"], "C": ["c", "$"], "D": ["d", "$"], "Y": ["y", "y"]]
            let seq = map[key]!
            var sub = Keys(keys: [seq[1]])
            return operate(seq[0], &sub, count: count, reg: reg, from: p)
        case "d", "c", "y", ">", "<", "=":
            return operate(key, &k, count: count, reg: reg, from: p)
        case "p", "P":
            put(after: key == "p", count: n, reg: reg)
            return .ok(true)
        case "J":
            join(count: max(2, n), at: p)
            return .ok(true)
        case "r":
            guard let c = k.next() else { return .more }
            let repl: String
            switch c {
            case "<CR>": repl = "\n"
            case "<Tab>": repl = "\t"
            default:
                if c.hasPrefix("<") && c.count > 1 { return .invalid }
                repl = c
            }
            var e = p
            for _ in 0..<n {
                guard e < lineEnd(p) else { return .invalid }
                e = next(e)
            }
            let s = repl == "\n" ? "\n" : String(repeating: repl, count: n)
            model.edit { model.replace(NSRange(location: p, length: e - p), s) }
            setCursor(repl == "\n" ? p + 1 : clampNormal(p + (s as NSString).length - (repl as NSString).length))
            return .ok(true)
        case "~":
            var e = p
            for _ in 0..<n where e < lineEnd(p) { e = next(e) }
            guard e > p else { return .invalid }
            let r = NSRange(location: p, length: e - p)
            model.edit { model.replace(r, toggleCase(text.substring(with: r))) }
            setCursor(clampNormal(e))
            return .ok(true)
        case "<C-a>", "<C-x>":
            return increment(key == "<C-a>" ? n : -n, at: p) ? .ok(true) : .invalid
        case "z":
            guard let z = k.next() else { return .more }
            switch z {
            case "z", "t", "b", ".", "<CR>", "-": model.host?.centerOnCaret()
            default: return .invalid
            }
            return .ok(false)
        case "<C-e>", "<C-y>":
            return .ok(false)
        case "g":
            guard let g = k.peek else { return .more }
            switch g {
            case "u", "U", "~":
                _ = k.next()
                return operate("g" + g, &k, count: count, reg: reg, from: p)
            case "v":
                _ = k.next()
                guard let lv = lastVisual else { return .invalid }
                anchor = min(lv.anchor, max(0, length - 1))
                vcursor = min(lv.cursor, max(0, length - 1))
                setMode(lv.linewise ? .visualLine : .visual)
                showVisual()
                return .ok(false)
            case "J":
                _ = k.next()
                join(count: max(2, n), at: p, spaces: false)
                return .ok(true)
            case "i":
                _ = k.next()
                enterInsert()
                return .ok(true)
            default: break
            }
            fallthrough
        default:
            switch motion(key, &k, from: p, count: count, op: nil) {
            case .more: return .more
            case .invalid: return .invalid
            case let .ok(t):
                if !t.keepColumn { column = nil }
                setCursor(clampNormal(t.pos))
                model.host?.scrollToCaret()
                return .ok(false)
            }
        }
    }

    private func visual(_ k: inout Keys) -> Parsed<Bool> {
        var reg: Character?
        switch readRegister(&k) {
        case .more: return .more
        case .invalid: return .invalid
        case let .ok(r): reg = r
        }
        let count = k.count()
        guard let key = k.next() else { return .more }
        let s = min(anchor, vcursor), e = max(anchor, vcursor)
        let linewise = mode == .visualLine
        let range: NSRange = linewise
            ? lineRange(s, e)
            : NSRange(location: s, length: min(length, next(e)) - s)

        switch key {
        case "<Esc>", "<C-[>", "<C-c>":
            leaveVisual(to: clampNormal(vcursor))
            return .ok(false)
        case "v", "V":
            let target: Mode = key == "v" ? .visual : .visualLine
            if mode == target { leaveVisual(to: clampNormal(vcursor)) } else { setMode(target); showVisual() }
            return .ok(false)
        case "o", "O":
            swap(&anchor, &vcursor)
            showVisual()
            return .ok(false)
        case ":":
            startCommand(":", from: mode, prefill: "'<,'>")
            return .ok(false)
        case "/", "?":
            startCommand(key, from: mode)
            return .ok(false)
        case "d", "x", "<Del>", "X", "D":
            let lw = linewise || key == "X" || key == "D"
            let r = lw ? lineRange(s, e) : range
            yank(r, linewise: lw, reg: reg, delete: true)
            leaveVisual(to: lw ? firstNonBlankAfterDelete(r.location) : clampNormal(r.location), keepSelection: false)
            return .ok(false)
        case "y", "Y":
            let lw = linewise || key == "Y"
            let r = lw ? lineRange(s, e) : range
            yank(r, linewise: lw, reg: reg, delete: false)
            leaveVisual(to: clampNormal(r.location))
            return .ok(false)
        case "c", "s", "C", "S", "R":
            let lw = linewise || key != "c" && key != "s"
            if lw {
                let r = lineRange(s, e)
                let fnb = firstNonBlank(r.location)
                let inner = NSRange(location: fnb, length: max(fnb, NSMaxRange(r) - (NSMaxRange(r) < length || text.hasSuffix("\n") ? 1 : 0)) - fnb)
                yank(r, linewise: true, reg: reg, delete: false)
                model.edit { model.replace(inner, "") }
                leaveVisual(to: fnb, keepSelection: false)
            } else {
                yank(range, linewise: false, reg: reg, delete: true)
                leaveVisual(to: range.location, keepSelection: false)
            }
            insertRepeat = 1
            enterInsert()
            return .ok(false)
        case ">", "<":
            shift(lines: lineNumber(s)...lineNumber(e), right: key == ">", times: max(1, count ?? 1))
            leaveVisual(to: firstNonBlank(startOfLine(lineNumber(s))))
            return .ok(false)
        case "~", "u", "U":
            let t = text.substring(with: range)
            let n = key == "~" ? toggleCase(t) : key == "u" ? t.lowercased() : t.uppercased()
            model.edit { model.replace(range, n) }
            leaveVisual(to: clampNormal(range.location))
            return .ok(false)
        case "J":
            join(count: max(2, lineNumber(e) - lineNumber(s) + 1), at: s)
            setMode(.normal)
            return .ok(false)
        case "p", "P":
            let content = register(reg)
            yank(range, linewise: linewise, reg: nil, delete: true)
            if let content {
                var t = content.text
                if linewise && !content.linewise { t += "\n" }
                if !linewise && content.linewise { t = "\n" + t.trimmingSuffix("\n") + "\n" }
                let at = range.location
                model.edit { model.replace(NSRange(location: at, length: 0), t) }
                leaveVisual(to: clampNormal(at + max(0, (t as NSString).length - 1)), keepSelection: false)
            } else {
                leaveVisual(to: clampNormal(range.location), keepSelection: false)
            }
            return .ok(false)
        case "r":
            guard let c = k.next() else { return .more }
            guard c.count == 1 || !c.hasPrefix("<") else { return .invalid }
            let t = text.substring(with: range)
            let n = String(t.map { $0 == "\n" ? "\n" : Character(c) })
            model.edit { model.replace(range, n) }
            leaveVisual(to: clampNormal(range.location))
            return .ok(false)
        case "i", "a":
            guard let c = k.next() else { return .more }
            guard let r = textObject(key, c, at: vcursor, count: max(1, count ?? 1)) else { return .invalid }
            if r.length > 0 {
                anchor = r.location
                vcursor = prev(NSMaxRange(r))
                if mode == .visualLine { setMode(.visual) }
                showVisual()
            }
            return .ok(false)
        case "I", "A":
            let at = key == "I" ? range.location : NSMaxRange(range)
            leaveVisual(to: at, keepSelection: false)
            setCursor(at)
            insertRepeat = 1
            enterInsert()
            return .ok(false)
        case "g":
            guard let g = k.next() else { return .more }
            if g == "u" || g == "U" || g == "~" {
                let t = text.substring(with: range)
                let n = g == "~" ? toggleCase(t) : g == "u" ? t.lowercased() : t.uppercased()
                model.edit { model.replace(range, n) }
                leaveVisual(to: clampNormal(range.location))
                return .ok(false)
            }
            var sub = Keys(keys: ["g", g])
            _ = sub.next()
            return visualMotion("g", &sub, count: count)
        default:
            return visualMotion(key, &k, count: count)
        }
    }

    private func visualMotion(_ key: String, _ k: inout Keys, count: Int?) -> Parsed<Bool> {
        switch motion(key, &k, from: vcursor, count: count, op: "v") {
        case .more: return .more
        case .invalid: return .invalid
        case let .ok(t):
            if !t.keepColumn { column = nil }
            vcursor = min(t.pos, max(0, length - (length > 0 && t.pos >= length ? 1 : 0)))
            if vcursor >= length && length > 0 { vcursor = length - 1 }
            showVisual()
            return .ok(false)
        }
    }

    private func leaveVisual(to p: Int, keepSelection: Bool = true) {
        setMode(.normal)
        setCursor(clampNormal(p))
    }

    private func lineRange(_ s: Int, _ e: Int) -> NSRange {
        let a = lineStart(s)
        var b = lineEnd(e)
        if b < length { b += 1 }
        return NSRange(location: a, length: b - a)
    }

    private func firstNonBlankAfterDelete(_ p: Int) -> Int {
        clampNormal(firstNonBlank(min(p, length)))
    }

    // MARK: operators

    private func operate(_ op: String, _ k: inout Keys, count: Int?, reg: Character?, from p: Int) -> Parsed<Bool> {
        let count2 = k.count()
        let total: Int? = (count == nil && count2 == nil) ? nil : max(1, count ?? 1) * max(1, count2 ?? 1)
        guard let key = k.next() else { return .more }
        let n = max(1, total ?? 1)
        var range: NSRange
        var linewise = false

        let opChar = op.count == 2 ? String(op.last!) : op
        if key == opChar || (op.hasPrefix("g") && (key == op || key == String(op.last!))) {
            // dd, cc, yy, >>, g~~ / g~g~: whole lines
            let lastLine = lineNumber(p) + n - 1
            if lastLine >= lineCount() && op != "y" { return .invalid }
            range = lineRange(p, startOfLine(min(lastLine, lineCount() - 1)))
            linewise = true
        } else if key == "i" || key == "a" {
            guard let c = k.next() else { return .more }
            guard let r = textObject(key, c, at: p, count: n) else { return .invalid }
            range = r
            linewise = c == "p"
        } else {
            switch motion(key, &k, from: p, count: total, op: op) {
            case .more: return .more
            case .invalid: return .invalid
            case let .ok(t):
                let a = min(p, t.pos), b = max(p, t.pos)
                switch t.kind {
                case .exclusive: range = NSRange(location: a, length: b - a)
                case .inclusive: range = NSRange(location: a, length: min(length, next(b)) - a)
                case .linewise:
                    range = lineRange(a, b)
                    linewise = true
                }
            }
        }

        switch op {
        case "d":
            if linewise {
                // the last line: take the newline before it instead
                if NSMaxRange(range) == length, range.location > 0, !(text.substring(with: range).hasSuffix("\n")) {
                    yank(range, linewise: true, reg: reg, delete: false)
                    let r = NSRange(location: range.location - 1, length: range.length + 1)
                    model.edit { model.replace(r, "") }
                    setCursor(firstNonBlankAfterDelete(lineStart(max(0, r.location))))
                } else {
                    yank(range, linewise: true, reg: reg, delete: true)
                    setCursor(firstNonBlankAfterDelete(range.location))
                }
            } else {
                yank(range, linewise: false, reg: reg, delete: true)
                setCursor(clampNormal(range.location))
            }
            return .ok(true)
        case "c":
            if linewise {
                yank(range, linewise: true, reg: reg, delete: false)
                let fnb = firstNonBlank(range.location)
                var end = NSMaxRange(range)
                if end > fnb, ch(end - 1) == 10 { end -= 1 }
                model.edit { model.replace(NSRange(location: fnb, length: max(0, end - fnb)), "") }
                setCursor(fnb)
            } else {
                yank(range, linewise: false, reg: reg, delete: true)
                setCursor(range.location)
            }
            insertRepeat = 1
            enterInsert()
            return .ok(true)
        case "y":
            yank(range, linewise: linewise, reg: reg, delete: false)
            if range.location < p || !linewise { setCursor(clampNormal(linewise ? max(range.location, min(p, range.location)) : range.location)) }
            return .ok(false)
        case ">", "<":
            let a = lineNumber(range.location)
            let b = lineNumber(max(range.location, NSMaxRange(range) - (linewise ? 1 : 0)))
            shift(lines: a...b, right: op == ">", times: 1)
            setCursor(firstNonBlank(startOfLine(a)))
            return .ok(true)
        case "=":
            setCursor(firstNonBlank(range.location))
            return .ok(false)
        default: // gu gU g~
            let t = text.substring(with: range)
            let new = op == "g~" ? toggleCase(t) : op == "gu" ? t.lowercased() : t.uppercased()
            model.edit { model.replace(range, new) }
            setCursor(clampNormal(range.location))
            return .ok(true)
        }
    }

    private func register(_ r: Character?) -> (text: String, linewise: Bool)? {
        switch r {
        case "+", "*":
            guard let t = model.host?.clipboardText() else { return nil }
            return (t, t.hasSuffix("\n") && registers["+"]?.text == t ? true : t.hasSuffix("\n"))
        case "_": return nil
        case let c?:
            return registers[Character(c.lowercased())]
        default:
            return registers["\""]
        }
    }

    private func yank(_ range: NSRange, linewise: Bool, reg: Character?, delete: Bool) {
        var t = text.substring(with: range)
        if linewise && !t.hasSuffix("\n") { t += "\n" }
        if reg != "_" {
            let entry = (t, linewise)
            switch reg {
            case "+", "*":
                model.host?.setClipboard(t)
                registers["+"] = entry
            case let c? where c.isUppercase:
                let lower = Character(c.lowercased())
                let old = registers[lower]
                registers[lower] = ((old?.text ?? "") + t, linewise || old?.linewise == true)
            case let c?:
                registers[c] = entry
            default: break
            }
            registers["\""] = entry
            if !delete { registers["0"] = entry }
        }
        if delete && range.length > 0 {
            model.edit { model.replace(range, "") }
        }
    }

    private func put(after: Bool, count: Int, reg: Character?) {
        guard let content = register(reg) else { return }
        let p = model.primary.ins
        let block = String(repeating: content.text, count: count)
        if content.linewise {
            if after {
                let le = lineEnd(p)
                if le < length {
                    model.edit { model.replace(NSRange(location: le + 1, length: 0), block) }
                    setCursor(firstNonBlank(le + 1))
                } else {
                    model.edit { model.replace(NSRange(location: le, length: 0), "\n" + block.trimmingSuffix("\n")) }
                    setCursor(firstNonBlank(le + 1))
                }
            } else {
                let at = lineStart(p)
                model.edit { model.replace(NSRange(location: at, length: 0), block) }
                setCursor(firstNonBlank(at))
            }
        } else {
            let at = after && p < lineEnd(p) ? next(p) : p
            model.edit { model.replace(NSRange(location: at, length: 0), block) }
            let n = (block as NSString).length
            setCursor(block.contains("\n") ? at : clampNormal(at + n - 1))
        }
    }

    private func join(count: Int, at p: Int, spaces: Bool = true) {
        var cursorAt = p
        model.edit {
            for _ in 1..<count {
                let le = lineEnd(model.primary.ins == p ? p : cursorAt)
                guard le < length else { break }
                var e = le + 1
                while let c = ch(e), c == 32 || c == 9 { e += 1 }
                var sep = ""
                if spaces {
                    let prevBlank = le > lineStart(le) && (ch(le - 1) == 32 || ch(le - 1) == 9)
                    if !prevBlank && e < length && ch(e) != 10 && ch(e) != 41 && le > lineStart(le) { sep = " " }
                }
                model.replace(NSRange(location: le, length: e - le), sep)
                cursorAt = le
            }
        }
        setCursor(clampNormal(cursorAt))
    }

    private func shift(lines: ClosedRange<Int>, right: Bool, times: Int) {
        let width = max(1, model.host?.tabWidth ?? 2) * times
        model.edit {
            for line in lines.reversed() {
                let s = startOfLine(line)
                let e = lineEnd(s)
                if right {
                    if e > s { model.replace(NSRange(location: s, length: 0), String(repeating: " ", count: width)) }
                } else {
                    var i = s
                    var n = 0
                    while i < e, n < width, let c = ch(i), c == 32 || c == 9 {
                        n += c == 9 ? width : 1
                        i += 1
                    }
                    model.replace(NSRange(location: s, length: i - s), "")
                }
            }
        }
    }

    private func toggleCase(_ s: String) -> String {
        String(s.map { c in
            let u = String(c).uppercased(), l = String(c).lowercased()
            return String(c) == u ? Character(l.count == 1 ? l : String(c)) : Character(u.count == 1 ? u : String(c))
        })
    }

    private func increment(_ by: Int, at p: Int) -> Bool {
        let ls = lineStart(p), le = lineEnd(p)
        var i = p
        // the number under or after the cursor
        while i > ls, let c = ch(i - 1), c >= 48 && c <= 57 { i -= 1 }
        while i < le, let c = ch(i), !(c >= 48 && c <= 57) { i += 1 }
        guard i < le else { return false }
        var s = i
        var e = i
        while e < le, let c = ch(e), c >= 48 && c <= 57 { e += 1 }
        if s > ls, ch(s - 1) == 45 { s -= 1 }
        guard let v = Int(text.substring(with: NSRange(location: s, length: e - s))) else { return false }
        let new = String(v + by)
        model.edit { model.replace(NSRange(location: s, length: e - s), new) }
        setCursor(s + (new as NSString).length - 1)
        return true
    }

    // MARK: insert & replace

    private func enterInsert(_ m: Mode = .insert) {
        insertKeys = []
        setMode(m)
    }

    private func leaveInsert() {
        if let rec = recording {
            lastChange = rec + insertKeys + ["<Esc>"]
            recording = nil
        }
        if insertRepeat > 1 && !insertKeys.isEmpty {
            let keys = insertKeys
            for _ in 1..<insertRepeat { replayInsert(keys) }
        }
        insertRepeat = 1
        let p = model.primary.ins
        setMode(.normal)
        setCursor(clampNormal(p > lineStart(p) ? prev(p) : p))
    }

    private func insertKey(_ key: String) -> Bool {
        switch key {
        case "<Esc>", "<C-[>", "<C-c>":
            leaveInsert()
            return true
        case "<C-w>", "<C-u>":
            let p = model.primary.ins
            let s = key == "<C-w>" ? wordBackward(p, false) : max(lineStart(p), firstNonBlank(p) < p ? firstNonBlank(p) : lineStart(p))
            let a = max(lineStart(p) == p ? max(0, p - 1) : lineStart(p), s)
            model.edit { model.replace(NSRange(location: a, length: p - a), "") }
            setCursor(a)
            insertKeys.append(key)
            return true
        case "<C-o>":
            return true
        default:
            if replaying {
                replayInsert([key])
                return true
            }
            if key.count == 1 || ["<CR>", "<BS>", "<Tab>", "<Del>"].contains(key) {
                insertKeys.append(key)
            }
            return false
        }
    }

    private func replaceKey(_ key: String) -> Bool {
        switch key {
        case "<Esc>", "<C-[>", "<C-c>":
            leaveInsert()
            return true
        case "<BS>", "<Left>":
            setCursor(max(lineStart(model.primary.ins), prev(model.primary.ins)))
            return true
        case "<CR>":
            let p = model.primary.ins
            model.edit { model.replace(NSRange(location: p, length: 0), "\n") }
            setCursor(p + 1)
            insertKeys.append(key)
            return true
        default:
            guard key.count == 1 else { return false }
            let p = model.primary.ins
            let len = p < lineEnd(p) ? next(p) - p : 0
            model.edit { model.replace(NSRange(location: p, length: len), key) }
            setCursor(p + (key as NSString).length)
            insertKeys.append(key)
            return true
        }
    }

    /// Type `keys` at the caret (repeating an insert).
    private func replayInsert(_ keys: [String]) {
        model.edit {
            for key in keys {
                let p = model.primary.ins
                switch key {
                case "<CR>": model.replace(NSRange(location: p, length: 0), "\n")
                case "<Tab>": model.replace(NSRange(location: p, length: 0), String(repeating: " ", count: max(1, model.host?.tabWidth ?? 2)))
                case "<BS>": if p > 0 { model.replace(NSRange(location: prev(p), length: p - prev(p)), "") }
                case "<Del>": if p < length { model.replace(NSRange(location: p, length: next(p) - p), "") }
                default:
                    if mode == .replace, p < lineEnd(p) {
                        model.replace(NSRange(location: p, length: next(p) - p), key)
                    } else {
                        model.replace(NSRange(location: p, length: 0), key)
                    }
                }
            }
        }
        setCursor(model.primary.ins)
    }

    private func repeatLast(count: Int?) {
        guard !lastChange.isEmpty, !replaying else { return }
        var keys = lastChange
        if let count {
            // the new count replaces the old one
            var i = 0
            if keys.first == "\"" { i = 2 }
            var j = i
            while j < keys.count, let d = Int(keys[j]), !(j == i && d == 0) { j += 1 }
            keys.replaceSubrange(i..<j, with: String(count).map { String($0) })
        }
        replaying = true
        let saved = lastChange
        pending = []
        model.host?.beginEditGroup()
        for key in keys { _ = handle(key) }
        model.host?.endEditGroup()
        if mode != .normal { _ = handle("<Esc>") }
        replaying = false
        lastChange = saved
        pending = ["."]
    }

    // MARK: command line

    private func startCommand(_ kind: String, from: Mode, prefill: String = "") {
        cmdKind = kind
        cmdline = prefill
        cmdReturn = from
        setMode(.command)
    }

    private func commandKey(_ key: String) {
        switch key {
        case "<Esc>", "<C-[>", "<C-c>":
            finishCommand()
        case "<BS>":
            if cmdline.isEmpty { finishCommand() } else { cmdline.removeLast() }
        case "<CR>":
            let line = cmdline, kind = cmdKind
            finishCommand(keepVisual: true)
            execute(kind, line)
        case "<C-u>":
            cmdline = ""
        default:
            if key.count == 1 { cmdline += key }
        }
    }

    private func finishCommand(keepVisual: Bool = false) {
        let back = cmdReturn
        mode = back
        onModeChange?(back)
        if back == .visual || back == .visualLine {
            if keepVisual && cmdKind == ":" {
                leaveVisual(to: min(anchor, vcursor))
            } else if !keepVisual {
                showVisual()
            }
        }
    }

    private func execute(_ kind: String, _ line: String) {
        if kind == "/" || kind == "?" {
            let forward = kind == "/"
            let pattern = line.isEmpty ? (lastSearch?.pattern ?? "") : line
            guard !pattern.isEmpty else { return }
            lastSearch = (pattern, forward)
            let from = mode == .visual || mode == .visualLine ? vcursor : model.primary.ins
            guard let p = search(pattern, from: from, forward: forward) else { return }
            if mode == .visual || mode == .visualLine {
                vcursor = p
                showVisual()
            } else {
                setCursor(clampNormal(p))
                model.host?.scrollToCaret()
            }
            return
        }
        ex(line)
    }

    /// Run an ex command (without the colon).
    public func ex(_ raw: String) {
        var cmd = raw.trimmingCharacters(in: .whitespaces)
        if cmd.hasPrefix(":") { cmd.removeFirst() }
        if cmd.isEmpty { return }
        // a bare line number
        if let n = Int(cmd) {
            setCursor(firstNonBlank(startOfLine(n - 1)))
            model.host?.scrollToCaret()
            return
        }
        if cmd == "$" {
            setCursor(firstNonBlank(startOfLine(lineCount() - 1)))
            model.host?.scrollToCaret()
            return
        }
        // a range in front of the command
        var range: ClosedRange<Int>?
        let cur = lineNumber(model.primary.ins)
        if cmd.hasPrefix("%") {
            range = 0...max(0, lineCount() - 1)
            cmd.removeFirst()
        } else if cmd.hasPrefix("'<,'>") {
            if let lv = lastVisual {
                range = lineNumber(min(lv.anchor, lv.cursor))...lineNumber(max(lv.anchor, lv.cursor))
            }
            cmd.removeFirst(5)
        } else if let m = cmd.range(of: #"^(\d+|\.|\$)(,(\d+|\.|\$))?"#, options: .regularExpression) {
            let parts = cmd[m].split(separator: ",").map { s -> Int in
                s == "." ? cur : s == "$" ? lineCount() - 1 : max(0, (Int(s) ?? 1) - 1)
            }
            range = parts[0]...max(parts[0], parts.last!)
            cmd.removeSubrange(m)
        }
        let name = String(cmd.prefix { $0.isLetter || $0 == "!" })
        let arg = cmd.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
        switch name {
        case "w", "w!", "write", "up", "update":
            if arg.isEmpty { onWrite?() } else if onCommand?(cmd) != true { message = "E492: Not an editor command: \(raw)" }
        case "q", "quit", "clo", "close": onQuit?(false)
        case "q!", "quit!", "clo!": onQuit?(true)
        case "wq", "x", "xit", "exit", "wq!", "x!":
            onWrite?()
            onQuit?(name.hasSuffix("!"))
        case "s", "substitute", "&":
            substitute(String(arg.isEmpty && name == "s" ? cmd.dropFirst(1) : cmd.dropFirst(name.count)), lines: range ?? cur...cur)
        case "d", "delete":
            let r = range ?? cur...cur
            let s = startOfLine(r.lowerBound), e = startOfLine(r.upperBound)
            yank(lineRange(s, e), linewise: true, reg: nil, delete: true)
            setCursor(firstNonBlankAfterDelete(min(s, length)))
        case "y", "yank":
            let r = range ?? cur...cur
            yank(lineRange(startOfLine(r.lowerBound), startOfLine(r.upperBound)), linewise: true, reg: nil, delete: false)
        case "j", "join":
            let r = range ?? cur...(cur + 1)
            join(count: max(2, r.count), at: startOfLine(r.lowerBound))
        case "noh", "nohlsearch", "set", "se", "syntax", "filetype":
            break
        case ">", "<":
            break
        default:
            if cmd.hasPrefix(">") || cmd.hasPrefix("<") {
                let r = range ?? cur...cur
                shift(lines: r, right: cmd.hasPrefix(">"), times: cmd.filter { $0 == ">" || $0 == "<" }.count)
                return
            }
            if onCommand?(cmd) != true {
                message = "E492: Not an editor command: \(raw)"
            }
        }
    }

    private func substitute(_ spec: String, lines: ClosedRange<Int>) {
        guard let delim = spec.first, !delim.isLetter, !delim.isNumber, delim != " " else {
            message = "E35: No previous regular expression"
            return
        }
        // split on unescaped delimiters
        var parts: [String] = [""]
        var escaped = false
        for c in spec.dropFirst() {
            if escaped {
                if c != delim { parts[parts.count - 1].append("\\") }
                parts[parts.count - 1].append(c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == delim, parts.count < 3 {
                parts.append("")
            } else {
                parts[parts.count - 1].append(c)
            }
        }
        if escaped { parts[parts.count - 1].append("\\") }
        let pattern = parts[0].isEmpty ? (lastSearch?.pattern ?? "") : parts[0]
        let repl = parts.count > 1 ? parts[1] : ""
        let flags = parts.count > 2 ? parts[2] : ""
        guard !pattern.isEmpty else { message = "E35: No previous regular expression"; return }
        guard let re = regex(flags.contains("i") ? pattern + "\\c" : pattern) else {
            message = "E486: Pattern not found: \(pattern)"
            return
        }
        lastSearch = (pattern, true)
        // vim's replacement syntax: & and \1 for groups, \n for a newline
        var template = ""
        var it = repl.makeIterator()
        while let c = it.next() {
            switch c {
            case "&": template += "$0"
            case "$": template += "\\$"
            case "\\":
                guard let n = it.next() else { template += "\\\\"; break }
                if n.isNumber { template += "$\(n)" } else if n == "n" || n == "r" { template += "\n" } else if n == "t" { template += "\t" } else if n == "&" { template += "&" } else { template += NSRegularExpression.escapedTemplate(for: String(n)) }
            default: template += String(c)
            }
        }
        let start = startOfLine(lines.lowerBound)
        let end = lineEnd(startOfLine(lines.upperBound))
        var total = 0
        var lastLine = lines.lowerBound
        model.edit {
            for line in lines.reversed() {
                let s = startOfLine(line), e = lineEnd(s)
                guard s >= start, e <= end || line == lines.upperBound else { continue }
                let r = NSRange(location: s, length: e - s)
                let lineText = text.substring(with: r)
                let matches = re.matches(in: lineText, range: NSRange(location: 0, length: (lineText as NSString).length))
                guard !matches.isEmpty else { continue }
                let use = flags.contains("g") ? matches : [matches[0]]
                var newText = lineText as NSString
                for m in use.reversed() {
                    let rep = re.replacementString(for: m, in: lineText, offset: 0, template: template)
                    newText = newText.replacingCharacters(in: m.range, with: rep) as NSString
                }
                total += use.count
                lastLine = max(lastLine, line)
                model.replace(r, newText as String)
            }
        }
        if total == 0 {
            message = "E486: Pattern not found: \(pattern)"
        } else {
            setCursor(firstNonBlank(startOfLine(lastLine)))
            if total > 1 { message = "\(total) substitutions" }
        }
    }
}

extension String {
    func trimmingSuffix(_ s: String) -> String {
        hasSuffix(s) ? String(dropLast(s.count)) : self
    }
}
