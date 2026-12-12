import AppKit
import PlarsKit

/// Key events as the keymaps and the Vim engine name them.
enum KeyNames {
    static let special: [UInt16: String] = [
        123: "left", 124: "right", 125: "down", 126: "up", 36: "return", 76: "enter", 48: "tab",
        51: "backspace", 117: "delete", 53: "escape", 115: "home", 119: "end", 116: "page_up", 121: "page_down",
        49: "space", 122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8",
        101: "f9", 109: "f10", 103: "f11", 111: "f12",
    ]
    static let modifierCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    static func mods(_ f: NSEvent.ModifierFlags) -> KeyMods {
        var m: KeyMods = []
        if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.control) { m.insert(.control) }
        if f.contains(.option) { m.insert(.option) }
        if f.contains(.command) { m.insert(.command) }
        return m
    }

    /// The chords a key press can match (see `Keymaps.eventChords`).
    static func chords(_ e: NSEvent) -> [Chord] {
        let m = mods(e.modifierFlags)
        if let name = special[e.keyCode] {
            return [Chord(name, m)]
        }
        guard let typed = e.charactersIgnoringModifiers?.first else { return [] }
        let base = e.characters(byApplyingModifiers: [])?.first ?? typed
        return Keymaps.eventChords(typed: Chord.keyName(forCharacter: typed), base: Chord.keyName(forCharacter: base), mods: m)
    }

    /// The key as the Vim engine reads it; nil for Command chords.
    static func vimKey(_ e: NSEvent) -> String? {
        let f = e.modifierFlags
        if f.contains(.command) { return nil }
        switch e.keyCode {
        case 53: return "<Esc>"
        case 36, 76: return "<CR>"
        case 51: return "<BS>"
        case 117: return "<Del>"
        case 48: return f.contains(.shift) ? "<S-Tab>" : "<Tab>"
        case 123: return "<Left>"
        case 124: return "<Right>"
        case 125: return "<Down>"
        case 126: return "<Up>"
        case 115: return "<Home>"
        case 119: return "<End>"
        case 116: return "<C-b>"
        case 121: return "<C-f>"
        default: break
        }
        if f.contains(.control) {
            guard let c = e.charactersIgnoringModifiers?.lowercased(), c.count == 1 else { return nil }
            return "<C-\(c)>"
        }
        guard let t = e.characters, !t.isEmpty else { return nil }
        if let u = t.unicodeScalars.first, u.value < 32 || (u.value >= 0xF700 && u.value <= 0xF8FF) { return nil }
        return t
    }
}

/// The editor's text view: draws the current line, extra carets and their
/// selections, the Vim block caret, breakpoint and execution lines; routes
/// keys through the keymap and the Vim engine; replicates typing at every
/// caret.
final class EditorTextView: NSTextView {
    weak var page: EditorPage?
    var blockCaret = false { didSet { needsDisplay = true } }
    var highlightLine = true
    var lineColor = NSColor.clear
    var caretSelectionColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.6)
    /// Brackets to box: the one at the caret and its match.
    var bracketBoxes: [Int] = []
    var breakpointLines: Set<Int> = []
    var execLine: Int?
    private var hoverTracking: NSTrackingArea?

    private var charWidth: CGFloat {
        let f = font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
        return max(4, ("M" as NSString).size(withAttributes: [.font: f]).width)
    }

    // MARK: keys

    override func keyDown(with event: NSEvent) {
        if let page, page.handleKey(event, equivalent: false) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, let page, page.handleKey(event, equivalent: true) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if let page, page.model.hasExtraCarets, replacementRange.location == NSNotFound, !hasMarkedText() {
            page.model.insertAtCarets([s])
            page.typed(s)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        page?.typed(s)
    }

    override func insertNewline(_ sender: Any?) {
        guard let page else { return super.insertNewline(sender) }
        let text = string as NSString
        let order = page.model.carets.indices.sorted { page.model.carets[$0].start < page.model.carets[$1].start }
        let texts = order.map { i -> String in "\n" + EditorTextView.indentation(text, at: page.model.carets[i].start) }
        if page.model.hasExtraCarets {
            page.model.insertAtCarets(texts)
        } else {
            insertText(texts[0], replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    /// The leading whitespace of the line holding `p`, up to `p`.
    static func indentation(_ text: NSString, at p: Int) -> String {
        let ls = text.lineRange(for: NSRange(location: min(p, text.length), length: 0)).location
        var e = ls
        while e < p, e < text.length, text.character(at: e) == 32 || text.character(at: e) == 9 { e += 1 }
        return text.substring(with: NSRange(location: ls, length: e - ls))
    }

    override func insertTab(_ sender: Any?) {
        guard let page else { return super.insertTab(sender) }
        let sel = selectedRange()
        let text = string as NSString
        let multiline = sel.length > 0 && text.substring(with: sel).contains("\n")
        if multiline || page.model.hasExtraCarets {
            _ = page.model.run("edit.indent")
            return
        }
        let width = max(1, page.settings.data.tabWidth)
        let ls = text.lineRange(for: NSRange(location: sel.location, length: 0)).location
        let col = sel.location - ls
        let n = width - col % width
        insertText(String(repeating: " ", count: n), replacementRange: sel)
    }

    override func insertBacktab(_ sender: Any?) {
        _ = page?.model.run("edit.outdent")
    }

    override func deleteBackward(_ sender: Any?) {
        guard let page else { return super.deleteBackward(sender) }
        if page.model.hasExtraCarets {
            page.model.deleteAtCarets(.charLeft)
            page.typed("")
            return
        }
        // smart backspace: in leading spaces, back to the previous indent stop
        let sel = selectedRange()
        let text = string as NSString
        if sel.length == 0, sel.location > 0 {
            let ls = text.lineRange(for: NSRange(location: sel.location, length: 0)).location
            let before = text.substring(with: NSRange(location: ls, length: sel.location - ls))
            if !before.isEmpty, before.allSatisfy({ $0 == " " }) {
                let width = max(1, page.settings.data.tabWidth)
                let col = before.count
                let n = col % width == 0 ? width : col % width
                let r = NSRange(location: sel.location - n, length: n)
                if shouldChangeText(in: r, replacementString: "") {
                    textStorage?.replaceCharacters(in: r, with: "")
                    didChangeText()
                }
                page.typed("")
                return
            }
        }
        super.deleteBackward(sender)
        page.typed("")
    }

    override func deleteForward(_ sender: Any?) {
        if let page, page.model.hasExtraCarets {
            page.model.deleteAtCarets(.charRight)
            return
        }
        super.deleteForward(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        // Escape: handled in handleKey; never NSTextView's completion
    }

    override func complete(_ sender: Any?) {
        page?.completion.trigger(manual: true)
    }

    override func paste(_ sender: Any?) {
        if let page, page.model.hasExtraCarets {
            _ = page.model.run("edit.paste")
            return
        }
        pasteAsPlainText(sender)
    }

    // MARK: drawing

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer else { return }
        let text = string as NSString
        let origin = textContainerOrigin

        func lineRect(_ line: Int) -> NSRect? {
            guard let page, line >= 0, line < page.lineIndex.lineCount else { return nil }
            let s = page.lineIndex.lineStart(line)
            let e = max(s, page.lineIndex.lineEnd(line))
            if s >= text.length && text.length > 0 && !text.hasSuffix("\n") { return nil }
            var r: NSRect
            if s >= text.length {
                r = lm.extraLineFragmentRect
            } else {
                let g = lm.glyphRange(forCharacterRange: NSRange(location: s, length: max(1, e - s)), actualCharacterRange: nil)
                r = lm.boundingRect(forGlyphRange: g, in: tc)
                let frag = lm.lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil)
                r.origin.y = frag.minY
                r.size.height = max(r.height, frag.height)
            }
            r.origin.x = 0
            r.size.width = bounds.width
            r.origin.y += origin.y
            return r
        }

        if highlightLine, let page, selectedRange().length == 0, !page.model.hasExtraCarets {
            if let r = lineRect(page.lineIndex.line(of: selectedRange().location)), r.intersects(rect) {
                lineColor.setFill()
                r.fill()
            }
        }
        for line in breakpointLines {
            if let r = lineRect(line), r.intersects(rect) {
                NSColor.systemRed.withAlphaComponent(0.12).setFill()
                r.fill()
            }
        }
        if let line = execLine, let r = lineRect(line), r.intersects(rect) {
            NSColor.systemYellow.withAlphaComponent(0.3).setFill()
            r.fill()
        }
        // the selections of extra carets
        if let page {
            caretSelectionColor.setFill()
            for c in page.model.extras where !c.isEmpty {
                let g = lm.glyphRange(forCharacterRange: c.range, actualCharacterRange: nil)
                lm.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { r, _ in
                    var rr = r
                    rr.origin.x += origin.x
                    rr.origin.y += origin.y
                    rr.fill()
                }
            }
        }
        // matching brackets
        if !bracketBoxes.isEmpty {
            NSColor.systemGray.withAlphaComponent(0.35).setStroke()
            for i in bracketBoxes where i < text.length {
                let g = lm.glyphRange(forCharacterRange: NSRange(location: i, length: 1), actualCharacterRange: nil)
                var r = lm.boundingRect(forGlyphRange: g, in: tc)
                r.origin.x += origin.x
                r.origin.y += origin.y
                let p = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
                NSColor.systemGray.withAlphaComponent(0.18).setFill()
                p.fill()
                p.stroke()
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let page, page.model.hasExtraCarets, let lm = layoutManager, let tc = textContainer else { return }
        let text = string as NSString
        insertionPointColor.setFill()
        for c in page.model.extras {
            let r = caretRect(c.ins, lm: lm, tc: tc, text: text)
            if blockCaret {
                insertionPointColor.withAlphaComponent(0.45).setFill()
                NSRect(x: r.minX, y: r.minY, width: charWidth, height: r.height).fill()
            } else {
                NSRect(x: r.minX, y: r.minY, width: 1.5, height: r.height).fill()
            }
        }
    }

    func caretRect(_ p: Int, lm: NSLayoutManager, tc: NSTextContainer, text: NSString) -> NSRect {
        let origin = textContainerOrigin
        var r: NSRect
        if p >= text.length {
            if text.length == 0 || text.hasSuffix("\n") {
                r = lm.extraLineFragmentRect
                r.size.width = 1
            } else {
                let g = lm.glyphIndexForCharacter(at: text.length - 1)
                let b = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
                r = NSRect(x: b.maxX, y: b.minY, width: 1, height: b.height)
            }
        } else {
            let g = lm.glyphIndexForCharacter(at: p)
            let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            let loc = lm.location(forGlyphAt: g)
            r = NSRect(x: frag.minX + loc.x, y: frag.minY, width: 1, height: frag.height)
        }
        r.origin.x += origin.x
        r.origin.y += origin.y
        return r
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        if blockCaret {
            var r = rect
            r.size.width = charWidth
            if flag {
                color.withAlphaComponent(0.45).setFill()
                r.fill()
            } else {
                setNeedsDisplay(r, avoidAdditionalLayout: true)
            }
            return
        }
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
    }

    override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
        var r = invalidRect
        if blockCaret { r.size.width += charWidth }
        super.setNeedsDisplay(r, avoidAdditionalLayout: flag)
    }

    // MARK: mouse

    func characterIndex(at viewPoint: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let p = NSPoint(x: viewPoint.x - textContainerOrigin.x, y: viewPoint.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let g = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        let r = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
        guard r.insetBy(dx: -2, dy: 0).contains(p) else { return nil }
        return lm.characterIndexForGlyph(at: g)
    }

    func insertionIndex(at viewPoint: NSPoint) -> Int {
        characterIndexForInsertion(at: viewPoint)
    }

    override func mouseDown(with event: NSEvent) {
        guard let page else { return super.mouseDown(with: event) }
        page.hover.close()
        page.completion.hide()
        let km = page.keymap
        let m = KeyNames.mods(event.modifierFlags)
        let p = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, m == km.addCursorClick, !m.isEmpty {
            page.model.toggleCaret(at: insertionIndex(at: p))
            return
        }
        if !km.boxDrag.isEmpty, m == km.boxDrag {
            boxDrag(from: event)
            return
        }
        if m.contains(.command), km.ctrlClickDefinition, event.clickCount == 1 {
            page.model.clearCarets()
            let i = insertionIndex(at: p)
            setSelectedRange(NSRange(location: i, length: 0))
            page.owner?.pageGotoDefinition(page)
            return
        }
        if m.isEmpty {
            page.model.clearCarets()
            page.model.markActive = false
        }
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { boxDrag(from: event) } else { super.otherMouseDown(with: event) }
    }

    /// Block selection: a caret per line between the press and the pointer.
    private func boxDrag(from event: NSEvent) {
        guard let page, let window else { return }
        window.makeFirstResponder(self)
        let start = convert(event.locationInWindow, from: nil)
        var moved = event.type == .leftMouseDown
        if moved { select(from: start, to: start) }
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .otherMouseDragged, .otherMouseUp]) {
            let p = convert(e.locationInWindow, from: nil)
            if e.type == .leftMouseUp || e.type == .otherMouseUp { break }
            if !moved && hypot(p.x - start.x, p.y - start.y) < 4 { continue }
            moved = true
            select(from: start, to: p)
            autoscroll(with: e)
        }
        func select(from a: NSPoint, to b: NSPoint) {
            let text = string as NSString
            let ia = insertionIndex(at: a), ib = insertionIndex(at: b)
            let la = page.lineIndex.line(of: ia), lb = page.lineIndex.line(of: ib)
            var lines: [(ins: Int, bound: Int)] = []
            let step = la <= lb ? 1 : -1
            var l = la
            while true {
                let ls = page.lineIndex.lineStart(l)
                guard let lr = lineGlyphY(l) else { break }
                let x1 = insertionIndex(at: NSPoint(x: a.x, y: lr))
                let x2 = insertionIndex(at: NSPoint(x: b.x, y: lr))
                let le = page.lineIndex.lineEnd(l)
                let c1 = min(max(ls, x1), le), c2 = min(max(ls, x2), le)
                lines.append((ins: c2, bound: c1))
                if l == lb { break }
                l += step
            }
            _ = text
            page.model.boxSelect(lines: lines)
            needsDisplay = true
        }
    }

    /// The middle y of line `line`, in view coordinates.
    private func lineGlyphY(_ line: Int) -> CGFloat? {
        guard let page, let lm = layoutManager, let tc = textContainer else { return nil }
        let text = string as NSString
        let s = page.lineIndex.lineStart(line)
        if s >= text.length {
            let r = lm.extraLineFragmentRect
            return r.midY + textContainerOrigin.y
        }
        let g = lm.glyphIndexForCharacter(at: s)
        _ = tc
        return lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil).midY + textContainerOrigin.y
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = hoverTracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        hoverTracking = t
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        page?.hover.pointerMoved(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        page?.hover.pointerLeft()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let page { page.owner?.pageFocused(page) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        page?.resetKeySequence()
        return super.resignFirstResponder()
    }
}
