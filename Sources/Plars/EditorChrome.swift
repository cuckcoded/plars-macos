import AppKit
import PlarsKit

// MARK: - gutter

/// Line numbers, breakpoints (click to toggle), the debugger's execution
/// line and Git change bars, beside the text.
final class GutterView: NSRulerView {
    weak var page: EditorPage?
    var showsNumbers = true { didSet { updateThickness() } }
    var showsGit = false { didSet { if showsGit != oldValue { updateThickness() }; needsDisplay = true } }
    var lineChanges: [UInt8] = [] { didSet { needsDisplay = true } }
    var theme = EditorTheme.named("auto", dark: false) { didSet { needsDisplay = true } }
    var font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private let markWidth: CGFloat = 14
    private let gitWidth: CGFloat = 4

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        clientView = scrollView?.documentView
        ruleThickness = 40
    }

    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func updateThickness() {
        let lines = max(page?.lineIndex.lineCount ?? 1, 99)
        let digits = CGFloat(String(lines).count)
        let w = ("8" as NSString).size(withAttributes: [.font: font]).width
        let numbers = showsNumbers ? digits * w + 10 : 0
        let t = ceil(markWidth + numbers + (showsGit ? gitWidth + 2 : 0))
        if abs(ruleThickness - t) > 0.5 { ruleThickness = t }
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let page, let tv = page.textView as NSTextView?, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        theme.background.setFill()
        bounds.fill()
        let idx = page.lineIndex
        if String(idx.lineCount).count != String(max(idx.lineCount - 1, 1)).count || ruleThickness < markWidth { updateThickness() }
        let text = page.text
        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let current = idx.line(of: tv.selectedRange().location)
        let numberAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.gutterText]
        let currentAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.foreground]
        let originY = tv.textContainerOrigin.y

        func draw(line: Int, fragment: NSRect) {
            let y = convert(NSPoint(x: 0, y: fragment.minY + originY), from: tv).y
            let h = fragment.height
            if showsNumbers {
                let s = "\(line + 1)" as NSString
                let attrs = line == current ? currentAttrs : numberAttrs
                let size = s.size(withAttributes: attrs)
                let right = ruleThickness - (showsGit ? gitWidth + 4 : 4)
                s.draw(at: NSPoint(x: right - size.width, y: y + (h - size.height) / 2), withAttributes: attrs)
            }
            if page.breakpoints.contains(line) {
                let d = min(10, h - 4)
                let r = NSRect(x: 2, y: y + (h - d) / 2, width: d, height: d)
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: r).fill()
            }
            if page.execLine == line {
                let p = NSBezierPath()
                let cy = y + h / 2
                p.move(to: NSPoint(x: 2, y: cy - 5))
                p.line(to: NSPoint(x: 11, y: cy))
                p.line(to: NSPoint(x: 2, y: cy + 5))
                p.close()
                NSColor.systemYellow.setFill()
                p.fill()
                NSColor.systemOrange.setStroke()
                p.stroke()
            }
            if showsGit, line < lineChanges.count, lineChanges[line] != 0 {
                let kind = lineChanges[line]
                let color: NSColor = kind == Git.added ? .systemGreen : kind == Git.modified ? .systemBlue : .systemRed
                color.setFill()
                let x = ruleThickness - gitWidth - 1
                let r = kind == Git.deleted ? NSRect(x: x, y: y - 3, width: gitWidth, height: 6) : NSRect(x: x, y: y, width: gitWidth, height: h)
                r.fill()
            }
        }

        if text.length == 0 {
            draw(line: 0, fragment: lm.extraLineFragmentRect.height > 0 ? lm.extraLineFragmentRect : NSRect(x: 0, y: 0, width: 1, height: font.pointSize + 4))
            return
        }
        var line = idx.line(of: chars.location)
        while line < idx.lineCount {
            let start = idx.lineStart(line)
            if start > NSMaxRange(chars) { break }
            if start >= text.length {
                // the empty last line after a final newline
                let r = lm.extraLineFragmentRect
                if r.height > 0 { draw(line: line, fragment: r) }
                break
            }
            let g = lm.glyphIndexForCharacter(at: start)
            let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            if frag.minY > visible.maxY { break }
            draw(line: line, fragment: frag)
            line += 1
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let page, let lm = page.textView.layoutManager else { return }
        let tv = page.textView
        let p = tv.convert(event.locationInWindow, from: nil)
        let y = p.y - tv.textContainerOrigin.y
        let line: Int
        if page.text.length == 0 || y >= lm.extraLineFragmentRect.minY && lm.extraLineFragmentRect.height > 0 && page.text.hasSuffix("\n") && y >= lm.extraLineFragmentRect.minY {
            line = page.lineIndex.lineCount - 1
        } else {
            let g = lm.glyphIndex(for: NSPoint(x: 0, y: max(0, y)), in: tv.textContainer!)
            line = page.lineIndex.line(of: lm.characterIndexForGlyph(at: g))
        }
        page.toggleBreakpoint(line: line)
    }
}

// MARK: - minimap

/// The whole file drawn small, with the visible part boxed; click or drag
/// to scroll.
final class MinimapView: NSView {
    weak var page: EditorPage?
    var theme = EditorTheme.named("auto", dark: false) { didSet { needsDisplay = true } }
    private let scale: CGFloat = 0.18

    override var isFlipped: Bool { true }

    /// Height of the drawn text, and how far it is shifted up so the
    /// visible part stays in view for long files.
    private func geometry() -> (content: CGFloat, offset: CGFloat)? {
        guard let page else { return nil }
        let tv = page.textView
        let content = tv.frame.height * scale
        let visible = page.scrollView.contentView.bounds
        let maxScroll = max(1, tv.frame.height - visible.height)
        let over = max(0, content - bounds.height)
        let offset = over * min(1, max(0, visible.minY / maxScroll))
        return (content, offset)
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.background.blended(withFraction: 0.04, of: theme.dark ? .white : .black)?.setFill()
        bounds.fill()
        guard let page, let (_, offset) = geometry(), let ctx = NSGraphicsContext.current?.cgContext else { return }
        let tv = page.textView
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let visible = page.scrollView.contentView.bounds
        // the part of the file that fits
        let fromY = offset / scale
        let toY = fromY + bounds.height / scale
        let glyphs = lm.glyphRange(forBoundingRect: NSRect(x: 0, y: fromY, width: tv.frame.width, height: toY - fromY), in: tc)
        ctx.saveGState()
        ctx.translateBy(x: 2, y: -offset)
        ctx.scaleBy(x: scale, y: scale)
        // draw lines of text as blocks: real glyphs at this size are a blur anyway, and much slower
        let text = page.text
        lm.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, range, _ in
            let chars = lm.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            var runStart = -1
            var color: NSColor = self.theme.foreground
            let storage = tv.textStorage
            var i = chars.location
            let end = NSMaxRange(chars)
            func flush(_ upTo: Int) {
                guard runStart >= 0 else { return }
                let g0 = lm.glyphIndexForCharacter(at: runStart)
                let g1 = lm.glyphIndexForCharacter(at: max(runStart, upTo - 1))
                let x0 = lm.location(forGlyphAt: g0).x
                let r1 = lm.boundingRect(forGlyphRange: NSRange(location: g1, length: 1), in: tc)
                color.withAlphaComponent(0.55).setFill()
                NSRect(x: x0 + used.minX - used.minX, y: used.minY + used.height * 0.2, width: max(2, r1.maxX - x0), height: used.height * 0.6).fill()
                runStart = -1
            }
            while i < end {
                let c = text.character(at: i)
                let blank = c == 32 || c == 9 || c == 10 || c == 13
                if blank {
                    flush(i)
                } else {
                    let fg = storage?.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor ?? self.theme.foreground
                    if runStart >= 0, fg != color { flush(i) }
                    if runStart < 0 { runStart = i; color = fg }
                }
                i += 1
            }
            flush(end)
        }
        // diagnostics
        for d in page.diagnostics {
            let line = d["range"]["start"]["line"].int ?? 0
            guard line < page.lineIndex.lineCount else { continue }
            let s = page.lineIndex.lineStart(line)
            guard s < text.length else { continue }
            let frag = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: s), effectiveRange: nil)
            ((d["severity"].int ?? 1) == 1 ? NSColor.systemRed : NSColor.systemOrange).withAlphaComponent(0.8).setFill()
            NSRect(x: 0, y: frag.minY, width: tv.frame.width, height: max(frag.height, 2 / scale)).fill()
        }
        ctx.restoreGState()
        // the viewport
        let box = NSRect(x: 0, y: visible.minY * scale - offset, width: bounds.width, height: visible.height * scale)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        box.fill()
        NSColor.labelColor.withAlphaComponent(0.2).setStroke()
        NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)).stroke()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
    }

    override func mouseDown(with event: NSEvent) { scroll(to: event) }
    override func mouseDragged(with event: NSEvent) { scroll(to: event) }

    private func scroll(to event: NSEvent) {
        guard let page, let (_, offset) = geometry() else { return }
        let p = convert(event.locationInWindow, from: nil)
        let visible = page.scrollView.contentView.bounds
        let target = (p.y + offset) / scale - visible.height / 2
        let maxY = max(0, page.textView.frame.height - visible.height)
        page.scrollView.contentView.scroll(to: NSPoint(x: visible.minX, y: min(max(0, target), maxY)))
        page.scrollView.reflectScrolledClipView(page.scrollView.contentView)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        page?.scrollView.scrollWheel(with: event)
    }
}

// MARK: - find bar

/// Find and replace in the file: match case, whole word, regular
/// expression; the number of matches; previous/next; replace, replace all.
final class FindBar: NSView, NSSearchFieldDelegate, NSTextFieldDelegate {
    weak var page: EditorPage?
    let field = NSSearchField()
    let replaceField = NSTextField()
    private let count = dimLabel("")
    private var caseButton: NSButton!
    private var wordButton: NSButton!
    private var regexButton: NSButton!
    private var replaceRow: NSStackView!
    private var matches: [NSRange] = []
    var matchCount: Int { matches.count }
    var showReplace = false {
        didSet { replaceRow.isHidden = !showReplace }
    }
    var preferredHeight: CGFloat { showReplace ? 68 : 36 }

    var query: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        field.placeholderString = "Find"
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self
        field.action = #selector(fieldChanged)
        replaceField.placeholderString = "Replace"
        replaceField.delegate = self
        count.alignment = .right
        count.widthAnchor.constraint(equalToConstant: 72).isActive = true
        caseButton = textToggle("Aa", "Match case")
        wordButton = textToggle("W", "Whole word")
        regexButton = textToggle(".*", "Regular expression")
        let up = iconButton("chevron.up", "Previous match") { [weak self] in self?.step(forward: false) }
        let down = iconButton("chevron.down", "Next match") { [weak self] in self?.step(forward: true) }
        let close = iconButton("xmark", "Close") { [weak self] in self?.page?.hideFind() }
        let row1 = hstack([field, count, caseButton, wordButton, regexButton, up, down, close])
        let replace = button("Replace") { [weak self] in self?.replaceOne() }
        let all = button("Replace All") { [weak self] in self?.replaceAll() }
        replaceRow = hstack([replaceField, replace, all])
        replaceRow.isHidden = true
        let col = vstack([row1, replaceRow], spacing: 6, align: .leading)
        col.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        replaceField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row1.translatesAutoresizingMaskIntoConstraints = false
        replaceRow.translatesAutoresizingMaskIntoConstraints = false
        // collapsed to height 0 when closed: the content's bottom gives way and is clipped
        clipsToBounds = true
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        let bottom = col.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor),
            col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor),
            bottom,
            row1.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -16),
            replaceRow.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func textToggle(_ title: String, _ tip: String) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.setButtonType(.pushOnPushOff)
        b.bezelStyle = .recessed
        b.toolTip = tip
        b.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        b.onAction { [weak self] in self?.update() }
        return b
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    @objc private func fieldChanged() { update() }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === field { update() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            if control === replaceField { replaceOne() } else {
                step(forward: !(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false))
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            page?.hideFind()
            return true
        default: return false
        }
    }

    private func regex() -> NSRegularExpression? {
        try? ProjectSearch.pattern(field.stringValue, matchCase: caseButton.state == .on,
                                   wholeWord: wordButton.state == .on, regex: regexButton.state == .on)
    }

    /// Recount and highlight the matches.
    func update(keepSelection: Bool = false) {
        guard let page, let lm = page.textView.layoutManager else { return }
        clearHighlights()
        matches = []
        guard !field.stringValue.isEmpty else {
            count.stringValue = ""
            return
        }
        guard let re = regex() else {
            count.stringValue = "invalid"
            return
        }
        let text = page.text
        matches = re.matches(in: text as String, range: NSRange(location: 0, length: text.length)).map(\.range).filter { $0.length > 0 }
        count.stringValue = "\(matches.count) found"
        let color = NSColor.systemYellow.withAlphaComponent(0.35)
        for r in matches.prefix(5000) {
            lm.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: r)
        }
        if !keepSelection, !matches.isEmpty {
            // select the first match from the caret, as you type
            let from = page.textView.selectedRange().location
            if let m = matches.first(where: { $0.location >= from }) ?? matches.first { select(m, focusEditor: false) }
        }
    }

    func clearHighlights() {
        guard let page, let lm = page.textView.layoutManager else { return }
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: page.text.length))
    }

    private func select(_ r: NSRange, focusEditor: Bool) {
        guard let page else { return }
        page.model.clearCarets()
        page.model.setPrimary(NSMaxRange(r), r.location)
        page.textView.scrollRangeToVisible(r)
        page.textView.showFindIndicator(for: r)
        if focusEditor { window?.makeFirstResponder(page.textView) }
    }

    func step(forward: Bool) {
        guard let page else { return }
        if matches.isEmpty { update(keepSelection: true) }
        guard !matches.isEmpty else { NSSound.beep(); return }
        let sel = page.textView.selectedRange()
        let m: NSRange
        if forward {
            m = matches.first { $0.location >= NSMaxRange(sel) && $0 != sel } ?? matches[0]
        } else {
            m = matches.last { NSMaxRange($0) <= sel.location && $0 != sel } ?? matches[matches.count - 1]
        }
        select(m, focusEditor: false)
    }

    private func replaceOne() {
        guard let page, let re = regex() else { return }
        let sel = page.textView.selectedRange()
        if matches.contains(sel) {
            let found = page.text.substring(with: sel)
            let (rep, _) = ProjectSearch.replace(found, re, with: replaceField.stringValue, regex: regexButton.state == .on)
            page.model.edit { page.model.replace(sel, rep) }
            page.model.setPrimary(sel.location + (rep as NSString).length, sel.location + (rep as NSString).length)
        }
        update(keepSelection: true)
        step(forward: true)
    }

    private func replaceAll() {
        guard let page, let re = regex() else { return }
        let (out, n) = ProjectSearch.replace(page.textView.string, re, with: replaceField.stringValue, regex: regexButton.state == .on)
        guard n > 0 else { return }
        let caret = page.textView.selectedRange().location
        page.model.edit { page.model.replace(NSRange(location: 0, length: page.text.length), out) }
        let p = min(caret, page.text.length)
        page.model.setPrimary(p, p)
        update(keepSelection: true)
        count.stringValue = "\(n) replaced"
    }
}
