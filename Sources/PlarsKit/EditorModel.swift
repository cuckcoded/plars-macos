import Foundation

/// What the editor model needs from the text view it drives. Offsets are
/// UTF-16 units, as in NSString.
public protocol TextHost: AnyObject {
    var text: NSString { get }
    /// Replace characters (undoably).
    func replace(_ range: NSRange, with string: String)
    /// Group the edits in between into one undo step.
    func beginEditGroup()
    func endEditGroup()
    /// The primary selection changed in the model: show it.
    func showPrimary(ins: Int, bound: Int)
    /// The extra carets changed: redraw.
    func caretsChanged()
    func scrollToCaret()
    var tabWidth: Int { get }
    /// Lines in a page, for page motions.
    var pageLines: Int { get }
    var lineComment: String? { get }
    var blockComment: (String, String)? { get }
    func setClipboard(_ s: String)
    func clipboardText() -> String?
    func undo()
    func redo()
    /// A short message for the status bar ("Mark set").
    func showMessage(_ s: String)
    func centerOnCaret()
    func showGotoLine()
}

/// A caret: where text goes (`ins`) and the other end of its selection (`bound`).
public struct Caret: Equatable {
    public var ins: Int
    public var bound: Int
    public init(_ ins: Int, _ bound: Int) { self.ins = ins; self.bound = bound }
    public init(at: Int) { ins = at; bound = at }
    public var start: Int { min(ins, bound) }
    public var end: Int { max(ins, bound) }
    public var range: NSRange { NSRange(location: start, length: end - start) }
    public var isEmpty: Bool { ins == bound }
}

public enum Motion { case left, right, up, down, lineStart, lineEnd, wordLeft, wordRight, pageUp, pageDown, docStart, docEnd }
public enum Deletion { case charLeft, charRight, wordLeft, wordRight, lineEnd }

/// Multiple carets and the editor commands the keymaps bind. The primary
/// caret is the text view's own selection (`carets[0]`); extra carets are
/// kept here and drawn by the view. Line commands work on every caret: the
/// lines each caret touches are merged into blocks and processed bottom-up so
/// earlier offsets stay valid.
public final class EditorModel {
    public weak var host: TextHost?
    public private(set) var carets: [Caret] = [Caret(at: 0)]
    /// Emacs: motions extend the selection while the mark is active.
    public var markActive = false
    public var emacsCopy = false
    private var expandStack: [((Int, Int), (Int, Int))] = []
    private var editDepth = 0
    private var lines: LineIndex?

    public init() {}

    var text: NSString { host?.text ?? "" }
    var idx: LineIndex {
        if let l = lines, l.length == text.length { return l }
        let l = LineIndex(text)
        lines = l
        return l
    }

    public var primary: Caret { carets[0] }
    public var extras: [Caret] { Array(carets.dropFirst()) }
    public var hasExtraCarets: Bool { carets.count > 1 }

    /// The view's selection changed (a click, its own key handling).
    public func primaryChanged(ins: Int, bound: Int) {
        guard editDepth == 0 else { return }
        carets[0] = Caret(ins, bound)
    }

    /// The text changed outside the model (typing at the primary caret,
    /// undo): move the extra carets as marks would move.
    public func textChanged(in range: NSRange, changeInLength delta: Int) {
        lines = nil
        guard editDepth == 0 else { return }
        let old = NSRange(location: range.location, length: range.length - delta)
        for i in carets.indices.dropFirst() {
            carets[i].ins = EditorModel.adjust(carets[i].ins, old, range.length)
            carets[i].bound = EditorModel.adjust(carets[i].bound, old, range.length)
        }
    }

    /// Where a position goes when `old` is replaced by `newLen` characters
    /// (marks with right gravity: text inserted at a mark goes before it).
    static func adjust(_ p: Int, _ old: NSRange, _ newLen: Int) -> Int {
        if p < old.location { return p }
        if p > NSMaxRange(old) { return p + newLen - old.length }
        return old.location + newLen
    }

    public func setCarets(_ c: [Caret]) {
        carets = c.isEmpty ? [Caret(at: 0)] : c
        refresh()
    }

    public func setPrimary(_ ins: Int, _ bound: Int) {
        carets[0] = Caret(clamp(ins), clamp(bound))
        host?.showPrimary(ins: carets[0].ins, bound: carets[0].bound)
    }

    func clamp(_ p: Int) -> Int { max(0, min(p, text.length)) }

    // MARK: editing primitives

    /// Replace text, moving every caret as marks move.
    public func replace(_ r: NSRange, _ s: String) {
        guard let host else { return }
        let r = NSRange(location: clamp(r.location), length: max(0, min(r.length, text.length - clamp(r.location))))
        let n = (s as NSString).length
        host.replace(r, with: s)
        lines = nil
        for i in carets.indices {
            carets[i].ins = EditorModel.adjust(carets[i].ins, r, n)
            carets[i].bound = EditorModel.adjust(carets[i].bound, r, n)
        }
    }

    func insert(_ s: String, at p: Int) { replace(NSRange(location: p, length: 0), s) }
    func delete(_ a: Int, _ b: Int) { replace(NSRange(location: min(a, b), length: abs(b - a)), "") }

    /// Run `f` as one undo step, then merge carets and show them.
    public func edit(_ f: () -> Void) {
        editDepth += 1
        host?.beginEditGroup()
        f()
        host?.endEditGroup()
        editDepth -= 1
        refresh()
    }

    /// Merge carets that touch or overlap (keeping the primary), then show them.
    public func refresh() {
        var all = carets.enumerated().map { ($0.offset, $0.element) }
        all.sort { ($0.1.start, $0.1.end) < ($1.1.start, $1.1.end) }
        var kept: [(Int, Caret)] = []
        for cur in all {
            if var prev = kept.last, cur.1.start < prev.1.end || cur.1.start == prev.1.start {
                let s = min(prev.1.start, cur.1.start), e = max(prev.1.end, cur.1.end)
                let keep = cur.0 == 0 ? cur : prev
                let fwd = keep.1.ins >= keep.1.bound
                prev = (keep.0, fwd ? Caret(e, s) : Caret(s, e))
                if s == e { prev.1 = keep.1 }
                kept[kept.count - 1] = prev
            } else {
                kept.append(cur)
            }
        }
        kept.sort { $0.0 < $1.0 }
        carets = kept.map(\.1)
        if carets.isEmpty { carets = [Caret(at: 0)] }
        for i in carets.indices {
            carets[i].ins = clamp(carets[i].ins)
            carets[i].bound = clamp(carets[i].bound)
        }
        host?.showPrimary(ins: carets[0].ins, bound: carets[0].bound)
        host?.caretsChanged()
    }

    public func addCaret(_ ins: Int, _ bound: Int) {
        carets.append(Caret(clamp(ins), clamp(bound)))
        refresh()
    }

    public func clearCarets() {
        guard hasExtraCarets else { return }
        carets = [carets[0]]
        refresh()
    }

    /// Remove the most recently added extra caret.
    public func popCaret() {
        guard hasExtraCarets else { return }
        carets.removeLast()
        refresh()
    }

    /// Alt+Click: remove the extra caret here, or keep the current caret and
    /// move the primary one here.
    public func toggleCaret(at p: Int) {
        if let i = carets.indices.dropFirst().first(where: { carets[$0].ins == p }) {
            carets.remove(at: i)
            refresh()
            return
        }
        if carets[0].ins == p { return }
        let old = carets[0]
        carets[0] = Caret(at: p)
        carets.append(old)
        refresh()
    }

    /// Block selection: one caret per line from the anchor's column to the
    /// pointer's; `columns` gives each line's offsets for the two x positions.
    public func boxSelect(lines: [(ins: Int, bound: Int)]) {
        guard let last = lines.last else { return }
        carets = [Caret(last.ins, last.bound)] + lines.dropLast().map { Caret($0.ins, $0.bound) }
        refresh()
        host?.scrollToCaret()
    }

    // MARK: text helpers

    public static func isWordChar(_ c: unichar) -> Bool {
        guard let s = Unicode.Scalar(c) else { return true } // surrogates: part of a letter
        return CharacterSet.alphanumerics.contains(s) || c == 95
    }

    func char(_ p: Int) -> unichar? { p >= 0 && p < text.length ? text.character(at: p) : nil }

    public func lineOf(_ p: Int) -> Int { idx.line(of: p) }
    public func lineStart(_ line: Int) -> Int { line >= idx.lineCount ? text.length : idx.lineStart(line) }
    public func lineEnd(_ line: Int) -> Int { line >= idx.lineCount ? text.length : idx.lineEnd(line) }
    public func lineEndAt(_ p: Int) -> Int { lineEnd(lineOf(p)) }
    public func lineStartAt(_ p: Int) -> Int { lineStart(lineOf(p)) }
    public var lineCount: Int { idx.lineCount }
    func isLineEnd(_ p: Int) -> Bool { p >= text.length || text.character(at: p) == 10 }

    public func firstNonBlank(_ p: Int) -> Int {
        var s = lineStartAt(p)
        while let c = char(s), c != 10, c == 32 || c == 9 { s += 1 }
        return s
    }

    func substring(_ a: Int, _ b: Int) -> String { text.substring(with: NSRange(location: a, length: max(0, b - a))) }
    func lineText(_ line: Int) -> String { substring(lineStart(line), lineEnd(line)) }

    /// Offset at (line, column), clamping the column to the line.
    public func offset(line: Int, column: Int) -> Int {
        let l = max(0, min(line, lineCount - 1))
        return min(lineStart(l) + max(0, column), lineEnd(l))
    }

    func nextChar(_ p: Int) -> Int {
        guard p < text.length else { return text.length }
        return NSMaxRange(text.rangeOfComposedCharacterSequence(at: p))
    }

    func prevChar(_ p: Int) -> Int {
        guard p > 0 else { return 0 }
        return text.rangeOfComposedCharacterSequence(at: p - 1).location
    }

    public func wordEnd(_ p: Int) -> Int {
        var e = p
        while let c = char(e), !EditorModel.isWordChar(c) { e += 1 }
        while let c = char(e), EditorModel.isWordChar(c) { e += 1 }
        return e
    }

    public func wordStart(_ p: Int) -> Int {
        var s = p
        while let c = char(s - 1), !EditorModel.isWordChar(c) { s -= 1 }
        while let c = char(s - 1), EditorModel.isWordChar(c) { s -= 1 }
        return s
    }

    /// The word around `p`.
    public func wordAt(_ p: Int) -> NSRange? {
        var s = p, e = p
        while let c = char(s - 1), EditorModel.isWordChar(c) { s -= 1 }
        while let c = char(e), EditorModel.isWordChar(c) { e += 1 }
        return s == e ? nil : NSRange(location: s, length: e - s)
    }

    // MARK: motion

    func motionTarget(_ p: Int, _ m: Motion) -> Int {
        switch m {
        case .left: return prevChar(p)
        case .right: return nextChar(p)
        case .up, .down, .pageUp, .pageDown:
            let page = max(1, host?.pageLines ?? 20)
            let delta = m == .up ? -1 : m == .down ? 1 : m == .pageUp ? -page : page
            let l = lineOf(p) + delta
            if l < 0 { return 0 }
            if l >= lineCount { return text.length }
            return offset(line: l, column: p - lineStartAt(p))
        case .lineStart:
            let f = firstNonBlank(p)
            return f == p ? lineStartAt(p) : f
        case .lineEnd: return lineEndAt(p)
        case .wordLeft: return wordStart(p)
        case .wordRight: return wordEnd(p)
        case .docStart: return 0
        case .docEnd: return text.length
        }
    }

    public func moveCarets(_ m: Motion, extend: Bool) {
        for i in carets.indices {
            let c = carets[i]
            let target: Int
            if m == .left && !extend && !c.isEmpty { target = c.start } else if m == .right && !extend && !c.isEmpty { target = c.end } else { target = motionTarget(c.ins, m) }
            carets[i] = Caret(target, extend ? c.bound : target)
        }
        refresh()
        host?.scrollToCaret()
    }

    // MARK: editing at every caret

    public func deleteAtCarets(_ kind: Deletion) {
        edit {
            for i in carets.indices {
                var c = carets[i]
                if c.isEmpty {
                    let p = c.ins
                    let other: Int
                    switch kind {
                    case .charLeft: other = motionTarget(p, .left)
                    case .charRight: other = motionTarget(p, .right)
                    case .wordLeft: other = motionTarget(p, .wordLeft)
                    case .wordRight: other = motionTarget(p, .wordRight)
                    case .lineEnd: other = isLineEnd(p) ? motionTarget(p, .right) : lineEndAt(p)
                    }
                    c = Caret(p, other)
                }
                delete(c.start, c.end)
            }
        }
    }

    /// Replace every caret's selection with `texts[i]` (in buffer order), or
    /// with `texts[0]` everywhere when the counts differ.
    public func insertAtCarets(_ texts: [String]) {
        guard !texts.isEmpty else { return }
        markActive = false
        edit {
            let order = carets.indices.sorted { carets[$0].start < carets[$1].start }
            for (k, i) in order.enumerated() {
                let t = texts.count == carets.count ? texts[k] : texts[0]
                let c = carets[i]
                replace(c.range, t)
                let at = c.start + (t as NSString).length
                carets[i] = Caret(at: at)
            }
        }
    }

    /// Completion with several carets: replace the text around every caret
    /// (`before`/`after` units) with the expanded snippet and select its first placeholder.
    public func completeAtCarets(_ insert: String, snippet: Bool, before: Int, after: Int) {
        let (plain, stop) = snippet ? Snippet.expand(insert) : (insert, nil)
        let n = (plain as NSString).length
        edit {
            for i in carets.indices {
                let at = carets[i].ins
                let s = max(0, at - before), e = min(text.length, at + after)
                replace(NSRange(location: s, length: e - s), plain)
                if let (off, len) = stop {
                    carets[i] = Caret(s + off + len, s + off)
                } else {
                    carets[i] = Caret(at: s + n)
                }
            }
        }
    }

    // MARK: commands

    /// Runs an editor command; false if it isn't one.
    @discardableResult
    public func run(_ cmd: String) -> Bool {
        let extend = markActive
        switch cmd {
        case "cursor.add-above": addCaretVertical(-1)
        case "cursor.add-below": addCaretVertical(1)
        case "cursor.add-next-match": addNextMatch(skip: false)
        case "cursor.skip-match": addNextMatch(skip: true)
        case "cursor.select-all-matches": selectAllMatches()
        case "cursor.line-ends": splitSelection(keepSelection: false)
        case "cursor.split-lines": splitSelection(keepSelection: true)
        case "cursor.undo": popCaret()
        case "line.duplicate": duplicate()
        case "line.copy-down": copyLines(down: true)
        case "line.copy-up": copyLines(down: false)
        case "line.delete": deleteLines()
        case "line.move-up": moveLines(down: false)
        case "line.move-down": moveLines(down: true)
        case "line.insert-below": insertLine(below: true)
        case "line.insert-above": insertLine(below: false)
        case "line.open": openLine()
        case "line.join": joinLines(withPrevious: false)
        case "line.join-previous": joinLines(withPrevious: true)
        case "line.select": selectLines()
        case "comment.line": toggleLineComment()
        case "comment.block": toggleBlockComment()
        case "edit.indent": indent(more: true)
        case "edit.outdent": indent(more: false)
        case "edit.cut": copy(cut: true)
        case "edit.copy": copy(cut: false)
        case "edit.paste": paste()
        case "edit.undo": host?.undo()
        case "edit.redo": host?.redo()
        case "edit.select-all":
            carets = [Caret(text.length, 0)]
            refresh()
        case "edit.delete-right": deleteAtCarets(.charRight)
        case "edit.delete-word-right": deleteAtCarets(.wordRight)
        case "edit.delete-word-left": deleteAtCarets(.wordLeft)
        case "edit.kill-line": killLine()
        case "edit.transpose": transpose()
        case "edit.upcase-word": changeCase(upper: true, word: true)
        case "edit.downcase-word": changeCase(upper: false, word: true)
        case "edit.upcase": changeCase(upper: true, word: false)
        case "edit.downcase": changeCase(upper: false, word: false)
        case "goto.bracket": gotoBracket()
        case "goto.line": clearCarets(); host?.showGotoLine()
        case "select.expand": expandSelection()
        case "select.shrink": shrinkSelection()
        case "move.left": moveCarets(.left, extend: extend)
        case "move.right": moveCarets(.right, extend: extend)
        case "move.up": moveCarets(.up, extend: extend)
        case "move.down": moveCarets(.down, extend: extend)
        case "move.line-start": moveCarets(.lineStart, extend: extend)
        case "move.line-end": moveCarets(.lineEnd, extend: extend)
        case "move.word-left": moveCarets(.wordLeft, extend: extend)
        case "move.word-right": moveCarets(.wordRight, extend: extend)
        case "move.page-up": moveCarets(.pageUp, extend: extend)
        case "move.page-down": moveCarets(.pageDown, extend: extend)
        case "move.doc-start": moveCarets(.docStart, extend: extend)
        case "move.doc-end": moveCarets(.docEnd, extend: extend)
        case "view.center": host?.centerOnCaret()
        case "mark.set":
            setPrimary(carets[0].ins, carets[0].ins)
            markActive = true
            host?.showMessage("Mark set")
        case "mark.cancel":
            markActive = false
            carets = [Caret(at: carets[0].ins)]
            refresh()
            host?.showMessage("Quit")
        case "mark.exchange":
            let c = carets[0]
            setPrimary(c.bound, c.ins)
            markActive = true
        default: return false
        }
        return true
    }

    // MARK: carets

    /// Grow the column of carets above/below the primary one, or shrink it
    /// when it extends the other way (like a block selection).
    func addCaretVertical(_ dir: Int) {
        let pline = lineOf(carets[0].ins)
        let ex = carets.indices.dropFirst()
        let lineOfC = { (i: Int) in self.lineOf(self.carets[i].ins) }
        let behind = ex.filter { (lineOfC($0) - pline) * dir < 0 }.max { abs(pline - lineOfC($0)) < abs(pline - lineOfC($1)) }
        let ahead = ex.contains { (lineOfC($0) - pline) * dir > 0 }
        if let far = behind, !ahead {
            carets.remove(at: far)
            refresh()
            return
        }
        let edge = ex.map(lineOfC).reduce(pline) { dir < 0 ? min($0, $1) : max($0, $1) }
        let line = edge + dir
        guard line >= 0, line < lineCount else { return }
        let col = carets[0].ins - lineStartAt(carets[0].ins)
        let t = offset(line: line, column: col)
        addCaret(t, t)
    }

    /// The primary selection; selects the word under the caret if empty.
    func needle() -> String? {
        let c = carets[0]
        if c.isEmpty {
            if let w = wordAt(c.ins) { setPrimary(NSMaxRange(w), w.location) }
            return nil
        }
        return substring(c.start, c.end)
    }

    func findNext(_ needle: String, from: Int) -> NSRange? {
        let taken = Set(carets.map(\.start))
        var at = from
        var wrapped = false
        while true {
            let r = at <= text.length ? text.range(of: needle, options: [.literal], range: NSRange(location: at, length: text.length - at)) : NSRange(location: NSNotFound, length: 0)
            if r.location != NSNotFound {
                if taken.contains(r.location) {
                    if wrapped && r.location >= from { return nil }
                    at = NSMaxRange(r)
                    continue
                }
                return r
            }
            if wrapped { return nil }
            wrapped = true
            at = 0
        }
    }

    func addNextMatch(skip: Bool) {
        guard let n = needle(), !n.isEmpty else { return }
        let last = hasExtraCarets ? carets.last : nil
        let from = last?.end ?? carets[0].end
        if skip {
            if last != nil {
                popCaret()
            } else {
                if let r = findNext(n, from: from) { setPrimary(NSMaxRange(r), r.location); host?.scrollToCaret() }
                return
            }
        }
        if let r = findNext(n, from: from) {
            addCaret(NSMaxRange(r), r.location)
        }
    }

    func selectAllMatches() {
        guard let n = needle() ?? needle(), !n.isEmpty else { return }
        while let r = findNext(n, from: 0) { carets.append(Caret(NSMaxRange(r), r.location)) }
        refresh()
    }

    /// One caret per line of the primary selection: at the line end, or
    /// (`keepSelection`) selecting that line's part of the selection.
    func splitSelection(keepSelection: Bool) {
        let c = carets[0]
        guard !c.isEmpty else { return }
        let first = lineOf(c.start)
        var last = lineOf(c.end)
        if last > first && c.end == lineStart(last) { last -= 1 }
        var ranges: [Caret] = []
        for line in first...last {
            let ls = line == first ? c.start : lineStart(line)
            let le = line == lineOf(c.end) ? c.end : lineEnd(line)
            ranges.append(keepSelection ? Caret(le, ls) : Caret(at: le))
        }
        let p = ranges.removeLast()
        carets = [p] + ranges
        refresh()
    }

    // MARK: line blocks

    /// (first, last) line of every caret, merged, top to bottom.
    public func lineBlocks() -> [(Int, Int)] {
        var blocks = carets.map { c -> (Int, Int) in
            let s = lineOf(c.start), e = lineOf(c.end)
            let last = e > s && c.end == lineStart(e) ? e - 1 : e
            return (s, last)
        }
        blocks.sort { $0 < $1 }
        var merged: [(Int, Int)] = []
        for b in blocks {
            if let m = merged.last, b.0 <= m.1 { merged[merged.count - 1].1 = max(m.1, b.1) } else { merged.append(b) }
        }
        return merged
    }

    /// Text of lines first...last, always ending in a newline.
    func blockText(_ first: Int, _ last: Int) -> String {
        substring(lineStart(first), lineEnd(last)) + "\n"
    }

    func duplicate() {
        // a selection inside one line duplicates just the selection
        let c = carets[0]
        if !hasExtraCarets, !c.isEmpty, lineOf(c.start) == lineOf(c.end) {
            let t = substring(c.start, c.end)
            edit { insert(t, at: carets[0].end) }
            return
        }
        copyLines(down: true)
    }

    /// Copy each block below (carets follow the copy) or above it.
    func copyLines(down: Bool) {
        edit {
            for (first, last) in lineBlocks().reversed() {
                let t = blockText(first, last)
                if down {
                    // inserting before the block pushes its carets onto the lower copy
                    insert(t, at: lineStart(first))
                } else {
                    var trimmed = t
                    while trimmed.hasSuffix("\n") { trimmed.removeLast() }
                    // carets stay on the upper copy
                    let saved = carets
                    insert("\n" + trimmed, at: lineEnd(last))
                    carets = saved
                }
            }
        }
    }

    func deleteLines() {
        edit {
            for (first, last) in lineBlocks().reversed() {
                var s = lineStart(first)
                var e = lineStart(last + 1)
                if last + 1 >= lineCount && first > 0 {
                    // last line has no newline: take the one before it instead
                    s = lineEnd(first - 1)
                    e = text.length
                }
                delete(s, e)
            }
        }
    }

    func moveLines(down: Bool) {
        let blocks = lineBlocks()
        let n = lineCount
        if blocks.contains(where: { down ? $0.1 + 1 >= n : $0.0 == 0 }) { return }
        edit {
            for (first, last) in (down ? blocks.reversed() : blocks) {
                if down {
                    // take the line below and put it above the block
                    let below = last + 1
                    let atEnd = below + 1 >= lineCount
                    let t = lineText(below)
                    if atEnd { delete(lineEnd(last), text.length) } else { delete(lineStart(below), lineStart(below + 1)) }
                    insert(t + "\n", at: lineStart(first))
                } else {
                    // take the line above and put it below the block
                    let above = first - 1
                    let t = lineText(above)
                    delete(lineStart(above), lineStart(first))
                    let l = last - 1
                    if l + 1 >= lineCount {
                        let saved = carets
                        insert("\n" + t, at: text.length)
                        carets = saved
                    } else {
                        // carets at the start of the next line stay put
                        let at = lineStart(l + 1)
                        let saved = carets
                        insert(t + "\n", at: at)
                        carets = saved.map { c in
                            Caret(c.ins > at ? c.ins + (t as NSString).length + 1 : c.ins, c.bound > at ? c.bound + (t as NSString).length + 1 : c.bound)
                        }
                    }
                }
            }
        }
        host?.scrollToCaret()
    }

    func leadingWhitespace(_ p: Int) -> String { substring(lineStartAt(p), firstNonBlank(p)) }

    func insertLine(below: Bool) {
        edit {
            for i in carets.indices {
                let p = carets[i].ins
                let indent = leadingWhitespace(p)
                if below {
                    let at = lineEndAt(p)
                    insert("\n" + indent, at: at)
                    let pos = at + 1 + (indent as NSString).length
                    carets[i] = Caret(at: pos)
                } else {
                    let at = lineStartAt(p)
                    insert(indent + "\n", at: at)
                    carets[i] = Caret(at: at + (indent as NSString).length)
                }
            }
        }
    }

    func openLine() {
        edit {
            for i in carets.indices {
                let at = carets[i].ins
                insert("\n", at: at)
                carets[i] = Caret(at: at)
            }
        }
    }

    /// Join each block's lines (a one-line block joins with the next line).
    func joinLines(withPrevious: Bool) {
        edit {
            for (f, l) in lineBlocks().reversed() {
                let (first, last) = withPrevious ? (f - 1, f) : (f, max(l, f + 1))
                if first < 0 || last >= lineCount { continue }
                for line in stride(from: last - 1, through: first, by: -1) {
                    let s = lineEnd(line)
                    let e = firstNonBlank(lineStart(line + 1))
                    let trailing = s > 0 && char(s - 1) == 32
                    let sep = isLineEnd(e) || trailing || s == lineStart(line) ? "" : " "
                    replace(NSRange(location: s, length: e - s), sep)
                    if withPrevious { carets[0] = Caret(at: s) }
                }
            }
        }
    }

    func selectLines() {
        for i in carets.indices {
            let c = carets[i]
            carets[i] = Caret(lineStart(lineOf(c.end) + 1), lineStart(lineOf(c.start)))
        }
        refresh()
    }

    // MARK: comments and indentation

    func toggleLineComment() {
        guard let tok = host?.lineComment else { return }
        let tl = (tok as NSString).length
        edit {
            for (first, last) in lineBlocks().reversed() {
                let ls = (first...last).map { lineText($0) }
                let filled = ls.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                if filled.isEmpty { continue }
                let uncomment = filled.allSatisfy { $0.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix(tok) }
                let indent = filled.map { $0.utf16.prefix { $0 == 32 || $0 == 9 }.count }.min() ?? 0
                for (i, t) in ls.enumerated().reversed() {
                    if t.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    let start = lineStart(first + i)
                    if uncomment {
                        let ws = t.utf16.prefix { $0 == 32 || $0 == 9 }.count
                        var n = tl
                        let u = Array(t.utf16)
                        if ws + n < u.count, u[ws + n] == 32 { n += 1 }
                        delete(start + ws, start + ws + n)
                    } else {
                        insert(tok + " ", at: start + indent)
                    }
                }
            }
        }
    }

    func toggleBlockComment() {
        guard let (open, close) = host?.blockComment else { return }
        edit {
            let order = carets.indices.sorted { carets[$0].start > carets[$1].start }
            for i in order {
                var c = carets[i]
                if c.isEmpty { c = Caret(lineEndAt(c.ins), firstNonBlank(c.ins)) }
                let t = substring(c.start, c.end)
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix(open), trimmed.hasSuffix(close), trimmed.count >= open.count + close.count {
                    let inner = String(trimmed.dropFirst(open.count).dropLast(close.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let lead = String(t.prefix { $0.isWhitespace })
                    let trail = String(t.reversed().prefix { $0.isWhitespace }.reversed())
                    replace(c.range, lead + inner + trail)
                } else {
                    insert(" " + close, at: c.end)
                    insert(open + " ", at: c.start)
                }
            }
        }
    }

    func indent(more: Bool) {
        let width = max(1, host?.tabWidth ?? 2)
        let unit = String(repeating: " ", count: width)
        // a single caret without a multi-line selection just inserts an indent
        let multiline = carets.contains { lineOf($0.start) != lineOf($0.end) }
        if more && !multiline && hasExtraCarets {
            insertAtCarets([unit])
            return
        }
        edit {
            for (first, last) in lineBlocks().reversed() {
                for line in stride(from: last, through: first, by: -1) {
                    let ls = lineStart(line)
                    if more {
                        if !isLineEnd(ls) { insert(unit, at: ls) }
                    } else {
                        let ws = leadingWhitespace(ls)
                        let n = ws.hasPrefix("\t") ? 1 : ws.prefix(width).prefix { $0 == " " }.count
                        delete(ls, ls + n)
                    }
                }
            }
        }
    }

    // MARK: clipboard

    /// Copy (or cut) every selection, or whole lines when nothing is selected.
    func copy(cut: Bool) {
        let sorted = carets.sorted { $0.start < $1.start }
        let anySel = sorted.contains { !$0.isEmpty }
        var parts: [String] = []
        var ranges: [(Int, Int)] = []
        if anySel {
            for c in sorted where !c.isEmpty {
                parts.append(substring(c.start, c.end))
                ranges.append((c.start, c.end))
            }
        } else {
            for (first, last) in lineBlocks() {
                parts.append(blockText(first, last))
                ranges.append((lineStart(first), lineStart(last + 1)))
            }
        }
        host?.setClipboard(anySel ? parts.joined(separator: "\n") : parts.joined())
        markActive = false
        if cut {
            edit { for (s, e) in ranges.reversed() { delete(s, e) } }
        } else if emacsCopy {
            setPrimary(carets[0].ins, carets[0].ins)
        }
    }

    func paste() {
        markActive = false
        guard let t = host?.clipboardText() else { return }
        var trimmed = t
        while trimmed.hasSuffix("\n") { trimmed.removeLast() }
        let ls = trimmed.components(separatedBy: "\n")
        if hasExtraCarets && ls.count == carets.count {
            insertAtCarets(ls)
        } else {
            insertAtCarets([t])
        }
        host?.scrollToCaret()
    }

    func killLine() {
        var killed = ""
        edit {
            for i in carets.indices {
                let s = carets[i].ins
                let e = isLineEnd(s) ? min(text.length, s + 1) : lineEndAt(s)
                if i == 0 { killed = substring(s, e) }
                delete(s, e)
            }
        }
        if !killed.isEmpty { host?.setClipboard(killed) }
    }

    func transpose() {
        edit {
            for i in carets.indices {
                var p = carets[i].ins
                if isLineEnd(p) && p != lineStartAt(p) { p = prevChar(p) }
                guard p > 0, !isLineEnd(p) else { continue }
                let a = prevChar(p), b = nextChar(p)
                let x = substring(a, p), y = substring(p, b)
                replace(NSRange(location: a, length: b - a), y + x)
                carets[i] = Caret(at: b)
            }
        }
    }

    func changeCase(upper: Bool, word: Bool) {
        edit {
            for i in carets.indices {
                let c = carets[i]
                let (s, e) = word || c.isEmpty ? (c.start, wordEnd(c.start)) : (c.start, c.end)
                let t = substring(s, e)
                let new = upper ? t.uppercased() : t.lowercased()
                let keep = !word && !c.isEmpty
                replace(NSRange(location: s, length: e - s), new)
                let end = s + (new as NSString).length
                carets[i] = Caret(end, keep ? s : end)
            }
        }
    }

    // MARK: brackets and selection

    func gotoBracket() {
        let p = carets[0].ins
        func isBracket(_ i: Int) -> Bool { char(i).map { "()[]{}".utf16.contains($0) } ?? false }
        guard let i = isBracket(p) ? p : (isBracket(p - 1) ? p - 1 : nil) else { return }
        if let j = EditorModel.matchingBracket(text, i) {
            carets = [Caret(at: j)]
            refresh()
            host?.scrollToCaret()
        }
    }

    public static func matchingBracket(_ t: NSString, _ i: Int) -> Int? {
        let pairs: [unichar: (unichar, unichar, Bool)] = [40: (40, 41, true), 91: (91, 93, true), 123: (123, 125, true),
                                                          41: (40, 41, false), 93: (91, 93, false), 125: (123, 125, false)]
        guard i >= 0, i < t.length, let (open, close, fwd) = pairs[t.character(at: i)] else { return nil }
        var depth = 0
        var j = i
        while j >= 0 && j < t.length {
            let c = t.character(at: j)
            if c == open { depth += fwd ? 1 : -1 } else if c == close { depth += fwd ? -1 : 1 }
            if depth == 0 { return j }
            j += fwd ? 1 : -1
        }
        return nil
    }

    /// Ranges enclosing [s, e): bracket/quote contents and the same with delimiters.
    public static func enclosingPairs(_ t: NSString, _ s: Int, _ e: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var depth = 0
        var i = s
        while i > 0 {
            i -= 1
            switch t.character(at: i) {
            case 41, 93, 125: depth += 1
            case 40, 91, 123:
                if depth == 0 {
                    if let j = matchingBracket(t, i), j >= e {
                        out.append((i + 1, j))
                        out.append((i, j + 1))
                    }
                } else {
                    depth -= 1
                }
            default: break
            }
        }
        // quotes and math on the same line
        for q: unichar in [34, 36] {
            var ls = s
            while ls > 0, t.character(at: ls - 1) != 10 { ls -= 1 }
            var le = min(e, t.length)
            while le < t.length, t.character(at: le) != 10 { le += 1 }
            var before = 0
            var lastQ = -1
            for k in ls..<s where t.character(at: k) == q { before += 1; lastQ = k }
            if before % 2 == 1 {
                var b = e
                while b < le, t.character(at: b) != q { b += 1 }
                if b < le {
                    out.append((lastQ + 1, b))
                    out.append((lastQ, b + 1))
                }
            }
        }
        return out
    }

    func expandSelection() {
        clearCarets()
        let c = carets[0]
        let cur = (c.start, c.end)
        if expandStack.last.map({ $0.1 }).map({ $0 != cur }) ?? true { expandStack.removeAll() }
        var cands: [(Int, Int)] = []
        if c.isEmpty, let w = wordAt(c.ins) { cands.append((w.location, NSMaxRange(w))) }
        cands += EditorModel.enclosingPairs(text, cur.0, cur.1)
        if lineOf(c.start) == lineOf(c.end) {
            cands.append((firstNonBlank(c.start), lineEndAt(c.start)))
            cands.append((lineStartAt(c.start), lineStart(lineOf(c.end) + 1)))
        }
        cands.append((0, text.length))
        let next = cands.filter { $0.0 <= cur.0 && $0.1 >= cur.1 && ($0.0, $0.1) != cur }.min { $0.1 - $0.0 < $1.1 - $1.0 }
        if let (a, b) = next {
            expandStack.append((cur, (a, b)))
            setPrimary(b, a)
        }
    }

    func shrinkSelection() {
        if let ((a, b), _) = expandStack.popLast() { setPrimary(b, a) }
    }
}

/// LSP snippets (`${1:default}`, `$0`).
public enum Snippet {
    /// Expand to plain text; also the first tab stop's (UTF-16 offset, length) in it.
    public static func expand(_ text: String) -> (String, (Int, Int)?) {
        let re = try! NSRegularExpression(pattern: #"\$\{(\d+):?([^}]*)\}|\$(\d+)"#)
        let ns = text as NSString
        var out = ""
        var stops: [(Int, Int, Int)] = []
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let numR = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 3)
            let n = Int(ns.substring(with: numR)) ?? 0
            let def = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
            stops.append((n == 0 ? Int.max : n, (out as NSString).length, (def as NSString).length))
            out += def
            last = NSMaxRange(m.range)
        }
        out += ns.substring(from: last)
        let first = stops.min { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        return (out, first)
    }
}
