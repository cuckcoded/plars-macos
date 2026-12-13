import AppKit
import PlarsKit

// MARK: - Markdown as attributed text

/// tinymist's Markdown (hovers, completion docs) as attributed text.
/// Code blocks longer than `maxCodeLines` show their first lines; `truncated`
/// says whether any was cut.
func attributedMarkdown(_ md: String, size: CGFloat = NSFont.systemFontSize, maxCodeLines: Int? = nil) -> (NSAttributedString, truncated: Bool) {
    let out = NSMutableAttributedString()
    let body = NSFont.systemFont(ofSize: size)
    let mono = NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular)
    let para = NSMutableParagraphStyle()
    para.paragraphSpacing = 6
    var truncated = false
    let codeBG = NSColor.textColor.withAlphaComponent(0.06)
    for block in Markdown.docBlocks(md) {
        if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
        switch block {
        case let .text(spans):
            for s in spans {
                var f = s.code ? mono : body
                if s.large { f = NSFont.systemFont(ofSize: size + 2, weight: .semibold) }
                if s.bold || s.italic { f = withTraits(f, bold: s.bold, italic: s.italic) }
                var a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
                if s.code { a[.backgroundColor] = codeBG }
                if s.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let l = s.link, let u = URL(string: l) { a[.link] = u }
                out.append(NSAttributedString(string: s.text, attributes: a))
            }
        case let .code(code):
            var c = code
            let lines = code.components(separatedBy: "\n")
            if let max = maxCodeLines, lines.count > max + 3 {
                c = lines.prefix(max).joined(separator: "\n") + "\n…"
                truncated = true
            }
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = 6
            p.headIndent = 6
            p.firstLineHeadIndent = 6
            out.append(NSAttributedString(string: c, attributes: [.font: mono, .foregroundColor: NSColor.labelColor,
                                                                  .backgroundColor: codeBG, .paragraphStyle: p]))
        case .rule:
            out.append(NSAttributedString(string: String(repeating: "─", count: 24),
                                          attributes: [.font: body, .foregroundColor: NSColor.separatorColor]))
        }
    }
    return (out, truncated)
}

// MARK: - completion

private final class EmphasizedRow: NSTableRowView {
    override var isEmphasized: Bool { get { true } set {} }
}

/// The completion list: opens on trigger characters, Ctrl+Space, or after
/// two typed word characters; filters as you type; Return or Tab inserts.
final class CompletionController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    unowned let page: EditorPage
    private var panel: NSPanel?
    private let table = NSTableView()
    private let doc = NSTextField(wrappingLabelWithString: "")
    private var all: [CompletionItem] = []
    private var shown: [CompletionItem] = []
    private var wordStart = 0
    private var requestID = 0
    private var line = 0

    init(page: EditorPage) {
        self.page = page
        super.init()
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    var visibleLabels: [String] { isVisible ? shown.map(\.label) : [] }

    private var caret: Int { page.textView.selectedRange().location }

    private func word() -> String {
        let t = page.text
        let c = min(caret, t.length)
        guard c >= wordStart else { return "" }
        return t.substring(with: NSRange(location: wordStart, length: c - wordStart))
    }

    /// Text was typed (empty for a deletion).
    func typed(_ s: String) {
        guard page.isTypst, page.lsp != nil else { return }
        if s.count == 1, let ch = s.first, CompletionItem.triggers.contains(ch) {
            trigger(manual: false, character: String(ch))
            return
        }
        if isVisible {
            if caret < wordStart || page.lineIndex.line(of: caret) != line || (s.count == 1 && !isWordish(s)) {
                hide()
            } else {
                refilter()
            }
            return
        }
        if s.count == 1, isWordish(s) {
            let ws = CompletionItem.wordStart(in: page.text, at: caret)
            if caret - ws >= 2 { trigger(manual: false) }
        }
    }

    private func isWordish(_ s: String) -> Bool {
        s.utf16.allSatisfy { EditorModel.isWordChar($0) || $0 == 45 }
    }

    func trigger(manual: Bool, character: String? = nil) {
        guard page.isTypst, let lsp = page.lsp else { return }
        page.flushChanges()
        let at = caret
        wordStart = CompletionItem.wordStart(in: page.text, at: at)
        line = page.lineIndex.line(of: at)
        requestID += 1
        let id = requestID
        var context: JSON = ["triggerKind": JSON(character == nil ? 1 : 2)]
        if let character { context["triggerCharacter"] = JSON(character) }
        let params: JSON = [
            "textDocument": ["uri": JSON(page.uri)],
            "position": page.lspPosition(at),
            "context": context,
        ]
        lsp.request("textDocument/completion", params) { [weak self] r in
            guard let self, id == self.requestID, case let .success(result) = r else { return }
            // the caret moved off while waiting?
            if self.caret < self.wordStart || self.page.lineIndex.line(of: self.caret) != self.line { return }
            self.all = CompletionItem.parse(result)
            self.refilter(manual: manual)
        }
    }

    private func refilter(manual: Bool = false) {
        shown = CompletionItem.filter(all, word: word())
        if shown.isEmpty {
            hide()
            return
        }
        // a single exact match needs no list
        if !manual, shown.count == 1, shown[0].label == word() {
            hide()
            return
        }
        show()
    }

    func caretMoved() {
        if caret < wordStart || page.lineIndex.line(of: caret) != line { hide() }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .popUpMenu
        let bg = NSVisualEffectView()
        bg.material = .menu
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 8
        bg.layer?.masksToBounds = true
        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.style = .plain
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        let sv = NSScrollView()
        sv.documentView = table
        sv.hasVerticalScroller = true
        sv.drawsBackground = false
        doc.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        doc.textColor = .secondaryLabelColor
        doc.maximumNumberOfLines = 6
        doc.lineBreakMode = .byWordWrapping
        let stack = NSStackView(views: [sv, doc])
        stack.orientation = .vertical
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 6, right: 6)
        stack.alignment = .leading
        fill(bg, with: stack)
        sv.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -10).isActive = true
        doc.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        doc.setContentCompressionResistancePriority(.required, for: .vertical)
        p.contentView = bg
        return p
    }

    private func show() {
        let p = panel ?? makePanel()
        panel = p
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.scrollRowToVisible(0)
        updateDoc()
        guard let window = page.textView.window else { return }
        let caretRect = page.textView.firstRect(forCharacterRange: NSRange(location: wordStart, length: 0), actualRange: nil)
        let rows = CGFloat(min(shown.count, 10))
        let height = rows * table.rowHeight + 14 + (doc.stringValue.isEmpty ? 0 : 54)
        let width: CGFloat = 440
        var origin = NSPoint(x: caretRect.minX - 28, y: caretRect.minY - height - 2)
        if let screen = window.screen?.visibleFrame {
            if origin.y < screen.minY { origin.y = caretRect.maxY + 2 }
            origin.x = min(max(screen.minX, origin.x), screen.maxX - width)
        }
        p.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        if p.parent == nil { window.addChildWindow(p, ordered: .above) }
        p.orderFront(nil)
    }

    func hide() {
        requestID += 1
        guard let p = panel, p.isVisible else { return }
        p.parent?.removeChildWindow(p)
        p.orderOut(nil)
    }

    private func updateDoc() {
        let r = table.selectedRow
        guard r >= 0, r < shown.count else { doc.stringValue = ""; return }
        let item = shown[r]
        var parts: [String] = []
        if !item.item["detail"].str.isEmpty { parts.append(item.item["detail"].str) }
        let d = item.documentation
        if !d.isEmpty, d != item.item["detail"].str { parts.append(Markdown.plain(Markdown.inlines(String(d.prefix(Markdown.maxDocLength))))) }
        doc.stringValue = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        doc.isHidden = doc.stringValue.isEmpty
    }

    /// Keys while the list is open.
    func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        switch e.keyCode {
        case 125: move(1); return true
        case 126: move(-1); return true
        case 121: move(8); return true
        case 116: move(-8); return true
        case 36, 76, 48:
            guard mods.isEmpty else { return false }
            accept()
            return true
        case 53: hide(); return true
        default:
            if e.modifierFlags.contains(.control), e.charactersIgnoringModifiers == "n" { move(1); return true }
            if e.modifierFlags.contains(.control), e.charactersIgnoringModifiers == "p" { move(-1); return true }
            return false
        }
    }

    func handle(_ sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)): accept()
        case #selector(NSResponder.cancelOperation(_:)): hide()
        default: return false
        }
        return true
    }

    private func move(_ d: Int) {
        guard !shown.isEmpty else { return }
        let r = max(0, min(shown.count - 1, table.selectedRow + d))
        table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    @objc private func doubleClicked() { accept() }

    func accept(index: Int? = nil) {
        let r = index ?? table.selectedRow
        guard r >= 0, r < shown.count else { hide(); return }
        let item = shown[r]
        hide()
        let text = page.text
        let cursor = caret
        let (insert, range) = item.insertion(in: text, wordStart: wordStart, cursor: cursor)
        let model = page.model
        if model.hasExtraCarets {
            model.completeAtCarets(insert, snippet: item.isSnippet, before: max(0, cursor - range.location),
                                   after: max(0, NSMaxRange(range) - cursor))
            return
        }
        let (plain, stop) = item.isSnippet && insert.contains("$") ? Snippet.expand(insert) : (insert, nil)
        let extra = TextEdits.replacements(item.item["additionalTextEdits"].arr, in: text)
        model.edit {
            // the extra edits (imports) are usually above; apply them bottom-up with the main one
            var edits = extra.map { ($0.0, $0.1, false) }
            edits.append((range, plain, true))
            edits.sort { $0.0.location > $1.0.location }
            for (r, t, main) in edits {
                model.replace(r, t)
                if main {
                    if let (off, len) = stop {
                        model.setPrimary(r.location + off + len, r.location + off)
                    } else {
                        let end = r.location + (plain as NSString).length
                        model.setPrimary(end, end)
                    }
                }
            }
        }
        // open the list again after `#set ` or `(`: snippets often end where more completion helps
        if let last = plain.last, CompletionItem.triggers.contains(last) || last == "(" {
            DispatchQueue.main.async { self.trigger(manual: false, character: String(last)) }
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { EmphasizedRow() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = shown[row]
        let icon = NSImageView(image: symbol(item.symbolName, item.label, size: 13) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        let name = label(item.label, size: 12)
        name.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        name.lineBreakMode = .byTruncatingTail
        let detail = dimLabel(item.detail, size: 11)
        detail.lineBreakMode = .byTruncatingTail
        detail.alignment = .right
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let s = hstack([icon, name, spacer(), detail], spacing: 6)
        s.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 8)
        return s
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateDoc() }
}

// MARK: - hover

/// The popover over the pointer: the diagnostics there and tinymist's docs.
final class HoverController: NSObject {
    unowned let page: EditorPage
    private var popover: NSPopover?
    private let timer = Debouncer(0.5)
    private var anchor: NSRange?
    private var requestID = 0

    init(page: EditorPage) {
        self.page = page
        super.init()
    }

    var isShown: Bool { popover?.isShown ?? false }

    func pointerMoved(_ p: NSPoint) {
        guard let i = page.textView.characterIndex(at: p) else {
            timer.cancel()
            if isShown, !(popover?.contentViewController?.view.window?.frame.contains(NSEvent.mouseLocation) ?? false) { close() }
            return
        }
        if let a = anchor, isShown, i >= a.location, i < max(NSMaxRange(a), a.location + 1) { return }
        if isShown { close() }
        timer.schedule { [weak self] in self?.fire(at: i) }
    }

    func pointerLeft() {
        timer.cancel()
    }

    func close() {
        timer.cancel()
        requestID += 1
        popover?.close()
        popover = nil
        anchor = nil
    }

    func fire(at i: Int) {
        guard page.textView.window?.isKeyWindow ?? false else { return }
        let diags = page.diagnostics(at: i)
        let word = page.model.wordAt(i) ?? NSRange(location: i, length: 1)
        requestID += 1
        let id = requestID
        guard let lsp = page.lsp, page.isTypst else {
            if !diags.isEmpty { show(diags: diags, docs: "", range: word) }
            return
        }
        page.flushChanges()
        let params: JSON = ["textDocument": ["uri": JSON(page.uri)], "position": page.lspPosition(i)]
        lsp.request("textDocument/hover", params) { [weak self] r in
            guard let self, id == self.requestID else { return }
            let docs = (try? r.get()).map(Hover.contents) ?? ""
            if diags.isEmpty && docs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            self.show(diags: diags, docs: docs, range: word)
        }
    }

    func show(diags: [JSON], docs: String, range: NSRange) {
        let vc = NSViewController()
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        for d in diags {
            let err = (d["severity"].int ?? 1) == 1
            let icon = NSImageView(image: symbol(err ? "xmark.octagon.fill" : "exclamationmark.triangle.fill", err ? "Error" : "Warning") ?? NSImage())
            icon.contentTintColor = err ? .systemRed : .systemOrange
            let msg = NSTextField(wrappingLabelWithString: d["message"].str)
            msg.isSelectable = true
            msg.preferredMaxLayoutWidth = 520
            root.addArrangedSubview(hstack([icon, msg], spacing: 8, align: .top))
        }
        if !docs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !diags.isEmpty { root.addArrangedSubview(separator()) }
            let tv = NSTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.textContainerInset = .zero
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = true
            let (text, truncated) = attributedMarkdown(docs, maxCodeLines: 12)
            tv.textStorage?.setAttributedString(text)
            let width: CGFloat = 520
            tv.frame = NSRect(x: 0, y: 0, width: width, height: 10)
            tv.layoutManager?.ensureLayout(for: tv.textContainer!)
            let used = tv.layoutManager?.usedRect(for: tv.textContainer!) ?? .zero
            let natural = min(width, max(160, ceil(used.width) + 4))
            tv.frame.size = NSSize(width: natural, height: ceil(used.height) + 4)
            let sv = NSScrollView()
            sv.documentView = tv
            sv.drawsBackground = false
            sv.hasVerticalScroller = used.height > 420
            sv.translatesAutoresizingMaskIntoConstraints = false
            sv.widthAnchor.constraint(equalToConstant: natural).isActive = true
            sv.heightAnchor.constraint(equalToConstant: min(420, ceil(used.height) + 4)).isActive = true
            root.addArrangedSubview(sv)
            if truncated {
                let lines = docs.components(separatedBy: "\n").count
                let more = button("Show all \(lines) lines") { [weak self] in
                    guard let self else { return }
                    let anchor = self.anchor ?? range
                    self.popover?.close()
                    self.showFull(diags: diags, docs: docs, range: anchor)
                }
                more.bezelStyle = .inline
                root.addArrangedSubview(more)
            }
        }
        vc.view = root
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .semitransient
        pop.animates = false
        popover?.close()
        popover = pop
        anchor = range
        guard let lm = page.textView.layoutManager, let tc = page.textView.textContainer else { return }
        let g = lm.glyphRange(forCharacterRange: NSIntersectionRange(range, NSRange(location: 0, length: page.text.length)), actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: g, in: tc)
        rect.origin.x += page.textView.textContainerOrigin.x
        rect.origin.y += page.textView.textContainerOrigin.y
        pop.show(relativeTo: rect, of: page.textView, preferredEdge: .maxY)
    }

    private func showFull(diags: [JSON], docs: String, range: NSRange) {
        // the same popover without cutting code blocks
        let vc = NSViewController()
        let tv = NSTextView()
        tv.isEditable = false
        tv.drawsBackground = false
        tv.textStorage?.setAttributedString(attributedMarkdown(docs).0)
        tv.frame = NSRect(x: 0, y: 0, width: 560, height: 10)
        tv.textContainerInset = NSSize(width: 10, height: 10)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let h = (tv.layoutManager?.usedRect(for: tv.textContainer!).height ?? 200) + 24
        let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: min(520, h)))
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.drawsBackground = false
        vc.view = sv
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .semitransient
        popover = pop
        anchor = range
        guard let lm = page.textView.layoutManager, let tc = page.textView.textContainer else { return }
        let g = lm.glyphRange(forCharacterRange: NSIntersectionRange(range, NSRange(location: 0, length: page.text.length)), actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: g, in: tc)
        rect.origin.x += page.textView.textContainerOrigin.x
        rect.origin.y += page.textView.textContainerOrigin.y
        pop.show(relativeTo: rect, of: page.textView, preferredEdge: .maxY)
    }
}
