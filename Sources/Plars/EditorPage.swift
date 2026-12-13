import AppKit
import PlarsKit
import PlarsCore

enum PageEvent {
    case textChanged, modified, cursor, save, diskChanged, breakpoint, status, focused
}

/// What a page needs from the window holding it.
protocol PageOwner: AnyObject {
    func pageEvent(_ page: EditorPage, _ ev: PageEvent)
    /// A `win.*` or `app.*` action bound in the keymap, or asked by Vim.
    func pageRunAction(_ page: EditorPage, _ action: String)
    func pageGotoDefinition(_ page: EditorPage)
    func pageFocused(_ page: EditorPage)
}

/// One open file: the text view in its scroll view, with the gutter, the
/// minimap and the find bar; keeps tinymist up to date with its text.
final class EditorPage: NSObject, TextHost, NSTextViewDelegate, NSTextStorageDelegate {
    weak var owner: PageOwner?
    private(set) var path: String
    let settings = Settings.shared
    let model = EditorModel()
    private(set) var vim: VimEngine?

    let view = NSView()
    let textView: EditorTextView
    let scrollView = NSScrollView()
    let gutter: GutterView
    let minimap = MinimapView()
    let findBar = FindBar()
    private(set) lazy var completion = CompletionController(page: self)
    private(set) lazy var hover = HoverController(page: self)
    private let undoStack = UndoManager()
    private var findHeight: NSLayoutConstraint!
    private var minimapWidth: NSLayoutConstraint!

    private(set) var savedText = ""
    private var savedMtime: Date?
    /// The file changed on disk under unsaved edits: auto-save waits for a
    /// reload or a save by hand, so it can't overwrite the new version.
    var diskConflict = false
    private(set) var lastModified = false
    var lsp: LSPClient?
    private var version = 0
    private var dirty = false
    private let changeTimer = Debouncer(0.12)
    private let autosaveTimer = Debouncer(2)
    private(set) var diagnostics: [JSON] = []
    private(set) var breakpoints: Set<Int> = []
    private(set) var execLine: Int?
    private var gitBase: String?
    private var keySeq: [Chord] = []
    /// Text shown in the status bar for this page: Vim's mode or command
    /// line, a pending key sequence, or a message.
    private(set) var statusText = ""
    private var styled: [StyledRange] = []
    private var theme = EditorTheme.named("auto", dark: false)
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var applyingModelEdit = 0
    private var settingSelection = false
    private var cachedIndex: LineIndex?
    private var settingsListener = 0

    var keymap: Keymap { Keymaps.get(settings.data.keymap) }
    var isTypst: Bool { Paths.isTypst(path) }
    var uri: String { Paths.uri(path) }
    var title: String { Paths.basename(path) }
    var text: NSString { textView.textStorage?.mutableString ?? "" }
    var string: String { textView.string }
    var isModified: Bool { textView.string != savedText }
    var lineIndex: LineIndex {
        if let l = cachedIndex, l.length == text.length { return l }
        let l = LineIndex(text)
        cachedIndex = l
        return l
    }

    init(path: String) {
        self.path = path
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        lm.addTextContainer(tc)
        textView = EditorTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: tc)
        gutter = GutterView(scrollView: scrollView, orientation: .verticalRuler)
        super.init()
        storage.delegate = self
        textView.page = self
        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        lm.allowsNonContiguousLayout = true
        model.host = self
        model.emacsCopy = false

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        gutter.page = self
        minimap.page = self

        findBar.page = self
        findBar.isHidden = true
        for v in [findBar, scrollView, minimap] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        findHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        minimapWidth = minimap.widthAnchor.constraint(equalToConstant: 96)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: view.topAnchor),
            findBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            findHeight,
            scrollView.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            minimap.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            minimap.leadingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            minimap.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            minimap.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            minimapWidth,
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        load()
        applySettings()
        settingsListener = settings.connect { [weak self] key in self?.settingChanged(key) }
    }

    deinit {
        settings.disconnect(settingsListener)
        NotificationCenter.default.removeObserver(self)
    }

    func setPath(_ p: String) {
        path = p
        rehighlight()
    }

    // MARK: file io

    @discardableResult
    func load() -> Bool {
        // never decode lossily: saving the result would corrupt the file
        guard let data = FileManager.default.contents(atPath: path), let s = String(data: data, encoding: .utf8) else {
            savedMtime = Paths.modificationDate(path)
            return false
        }
        model.clearCarets()
        applyingModelEdit += 1
        textView.string = s
        applyingModelEdit -= 1
        undoStack.removeAllActions()
        savedText = s
        cachedIndex = nil
        rehighlight()
        setSelection(0, 0)
        savedMtime = Paths.modificationDate(path)
        diskConflict = false
        updateModified()
        gutter.needsDisplay = true
        minimap.needsDisplay = true
        return true
    }

    func reload() {
        let (line, col) = cursorPosition
        load()
        goto(line: line, column: col, scroll: false)
        dirty = true
        flushChanges()
    }

    func save() throws {
        let s = textView.string
        try Files.writeAtomic(path, s)
        savedText = s
        savedMtime = Paths.modificationDate(path)
        diskConflict = false
        updateModified()
        if let lsp, isTypst {
            flushChanges()
            lsp.didSave(path: path)
        }
    }

    /// Forget the edits as far as "modified" goes (saved or discarded elsewhere).
    func markSaved() {
        savedText = textView.string
        updateModified()
    }

    /// Changed on disk since we loaded/saved it? A new date alone (a `touch`,
    /// a sync tool, a rewrite with the same text) doesn't count: only a
    /// different text would be lost by saving over it.
    var diskChanged: Bool {
        guard let now = Paths.modificationDate(path), let saved = savedMtime, now != saved else { return false }
        mtimeMoved = true
        guard let data = FileManager.default.contents(atPath: path) else { return true }
        if data == Data(savedText.utf8) {
            savedMtime = now // same text: nothing to report, now or later
            return false
        }
        return true
    }

    /// The file's date moved while its text stayed the same (for the smoke test).
    private(set) var mtimeMoved = false

    /// `diskChanged`, re-armed so it reports once.
    func takeDiskChange() -> Bool {
        let c = diskChanged
        if c { savedMtime = Paths.modificationDate(path) }
        return c
    }

    private func updateModified() {
        let m = isModified
        if m != lastModified {
            lastModified = m
            owner?.pageEvent(self, .modified)
        }
    }

    // MARK: git

    /// The file's text at HEAD, or nil when Git is off or the file isn't in HEAD.
    func setGitBase(_ base: String?) {
        gitBase = base
        updateGitMarks()
    }

    private func updateGitMarks() {
        gutter.lineChanges = gitBase.map { Git.lineChanges($0, textView.string) } ?? []
        gutter.showsGit = gitBase != nil
    }

    // MARK: LSP

    func attachLSP(_ l: LSPClient?) {
        if let l, isTypst {
            version += 1
            l.didOpen(path: path, text: textView.string, version: version)
        }
        lsp = l
    }

    func detachLSP() {
        if let lsp, isTypst {
            flushChanges()
            lsp.didClose(path: path)
        }
        lsp = nil
    }

    func flushChanges() {
        changeTimer.cancel()
        guard dirty else { return } // tinymist already has this text
        dirty = false
        if let lsp, isTypst {
            version += 1
            lsp.didChange(path: path, text: textView.string, version: version)
        }
    }

    func lspPosition(_ offset: Int) -> JSON { lineIndex.lspPosition(offset) }
    func offset(_ pos: JSON) -> Int { lineIndex.offset(pos) }

    // MARK: diagnostics

    func setDiagnostics(_ d: [JSON]) {
        diagnostics = d
        drawDiagnostics()
        minimap.needsDisplay = true
    }

    private func drawDiagnostics() {
        guard let lm = textView.layoutManager else { return }
        let all = NSRange(location: 0, length: text.length)
        lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: all)
        lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: all)
        let style = NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue
        for d in diagnostics {
            var r = lineIndex.range(d["range"])
            if r.length == 0 { r.length = 1 }
            r = NSIntersectionRange(r, all)
            if r.length == 0, r.location > 0 { r = NSRange(location: r.location - 1, length: 1) }
            guard r.length > 0 else { continue }
            let err = (d["severity"].int ?? 1) == 1
            lm.addTemporaryAttributes([.underlineStyle: style, .underlineColor: err ? NSColor.systemRed : NSColor.systemOrange],
                                      forCharacterRange: r)
        }
    }

    /// The diagnostics whose underline covers the character at `p`.
    func diagnostics(at p: Int) -> [JSON] {
        diagnostics.filter { d in
            var r = lineIndex.range(d["range"])
            if r.length == 0 { r.length = 1 }
            return p >= r.location && p < NSMaxRange(r)
        }
    }

    // MARK: breakpoints & execution line

    func toggleBreakpoint(line: Int? = nil) {
        let l = line ?? cursorPosition.line
        if breakpoints.contains(l) { breakpoints.remove(l) } else { breakpoints.insert(l) }
        syncMarks()
        owner?.pageEvent(self, .breakpoint)
    }

    func setBreakpoints(_ lines: [Int]) {
        breakpoints = Set(lines)
        syncMarks()
    }

    func setExecLine(_ line: Int?) {
        execLine = line
        syncMarks()
        if let line {
            let p = lineIndex.lineStart(line)
            textView.scrollRangeToVisible(NSRange(location: p, length: 0))
        }
    }

    private func syncMarks() {
        textView.breakpointLines = breakpoints
        textView.execLine = execLine
        textView.needsDisplay = true
        gutter.needsDisplay = true
    }

    // MARK: navigation

    var cursorPosition: (line: Int, column: Int) {
        let p = lineIndex.position(textView.selectedRange().location)
        return (p.line, p.character)
    }

    func goto(line: Int, column: Int, scroll: Bool = true, selectTo: (Int, Int)? = nil, flash: Bool = false) {
        let idx = lineIndex
        let p = idx.offset(line: line, character: column)
        model.clearCarets()
        if let (l2, c2) = selectTo {
            setSelection(idx.offset(line: l2, character: c2), p)
        } else {
            setSelection(p, p)
        }
        if scroll {
            DispatchQueue.main.async { self.center(on: p) }
        }
        if flash { flashLine(line) }
    }

    func gotoLSP(_ pos: JSON, flash: Bool = true) {
        let p = lineIndex.position(lineIndex.offset(pos))
        goto(line: p.line, column: p.character, flash: flash)
    }

    func flashLine(_ line: Int) {
        guard let lm = textView.layoutManager, line < lineIndex.lineCount else { return }
        let s = lineIndex.lineStart(line), e = lineIndex.lineEnd(line)
        let r = NSRange(location: s, length: max(1, e - s))
        let all = NSIntersectionRange(r, NSRange(location: 0, length: text.length))
        guard all.length > 0 else { return }
        let color = NSColor(red: 1, green: 0.85, blue: 0.2, alpha: 0.35)
        lm.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: all)
        after(0.9) { [weak self] in
            guard let self, let lm = self.textView.layoutManager else { return }
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: self.text.length))
        }
    }

    /// Scroll so that offset `p` sits about a fifth from the top.
    func center(on p: Int, fraction: CGFloat = 0.2) {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return }
        let n = text.length
        var rect: NSRect
        if n == 0 {
            rect = .zero
        } else {
            let g = lm.glyphRange(forCharacterRange: NSRange(location: min(p, n - 1), length: n > 0 ? 1 : 0), actualCharacterRange: nil)
            lm.ensureLayout(forGlyphRange: g)
            rect = lm.boundingRect(forGlyphRange: g, in: tc)
        }
        let visible = scrollView.contentView.bounds
        let y = max(0, rect.minY + textView.textContainerOrigin.y - visible.height * fraction)
        let maxY = max(0, textView.frame.height - visible.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(y, maxY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Typst's symbol `name` written to fit where the caret is, in place of
    /// the selection; its character outside Typst files.
    func insertSymbol(name: String, glyph: String) {
        let at = textView.selectedRange()
        let snippet = isTypst ? TypstCore.symbolSnippet(text: textView.string, offset: at.location, name: name, glyph: glyph) : glyph
        textView.insertText(snippet, replacementRange: at)
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: find bar

    func showFind(replace: Bool) {
        findBar.isHidden = false
        findBar.showReplace = replace
        findHeight.constant = findBar.preferredHeight
        let sel = textView.selectedRange()
        if sel.length > 0 {
            let s = text.substring(with: sel)
            if !s.contains("\n") { findBar.query = s }
        }
        findBar.focus()
        findBar.update()
    }

    func hideFind() {
        findBar.isHidden = true
        findHeight.constant = 0
        findBar.clearHighlights()
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: settings

    private func settingChanged(_ key: String) {
        switch key {
        case "recent_projects", "bookmarks", "hidden_sidebar_tabs", "tinymist_path", "preview_invert", "preview_renderer",
             "follow_cursor", "partial_rendering", "auto_save":
            break
        default: applySettings()
        }
    }

    func applySettings() {
        let s = settings.data
        theme = EditorTheme.named(s.styleScheme, dark: NSApp.isDark)
        font = editorFont(s, size: CGFloat(s.fontSize))
        textView.font = font
        textView.backgroundColor = theme.background
        textView.insertionPointColor = theme.foreground
        textView.selectedTextAttributes = [.backgroundColor: theme.selection]
        textView.caretSelectionColor = theme.selection.withAlphaComponent(0.8)
        textView.lineColor = theme.currentLine
        textView.highlightLine = s.highlightCurrentLine
        textView.typingAttributes = [.font: font, .foregroundColor: theme.foreground]
        scrollView.backgroundColor = theme.background
        let para = NSMutableParagraphStyle()
        para.defaultTabInterval = CGFloat(max(1, s.tabWidth)) * ("M" as NSString).size(withAttributes: [.font: font]).width
        para.tabStops = []
        textView.defaultParagraphStyle = para
        // wrapping
        if s.wrapText {
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width, height: .greatestFiniteMagnitude)
            scrollView.hasHorizontalScroller = false
            textView.frame.size.width = scrollView.contentSize.width
        } else {
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            scrollView.hasHorizontalScroller = true
        }
        gutter.showsNumbers = s.showLineNumbers
        gutter.theme = theme
        gutter.font = NSFont.monospacedDigitSystemFont(ofSize: max(8, CGFloat(s.fontSize) - 1), weight: .regular)
        gutter.updateThickness()
        minimap.isHidden = !s.showMinimap
        minimapWidth.constant = s.showMinimap ? 96 : 0
        minimap.theme = theme
        rehighlight()
        resetKeySequence()
        setVim(keymap.vim)
        model.emacsCopy = keymap.id == "emacs"
        textView.needsDisplay = true
    }

    private func setVim(_ on: Bool) {
        if on, vim == nil {
            let v = VimEngine(model: model)
            v.onWrite = { [weak self] in
                guard let self else { return }
                self.owner?.pageEvent(self, .save)
            }
            v.onQuit = { [weak self] _ in
                guard let self else { return }
                self.owner?.pageRunAction(self, "win.close-tab")
            }
            v.onCommand = { [weak self] cmd in
                guard let self else { return false }
                switch cmd {
                case "wa", "wall": self.owner?.pageRunAction(self, "win.save-all")
                case "qa", "qa!", "qall", "wqa", "xa":
                    if cmd == "wqa" || cmd == "xa" { self.owner?.pageRunAction(self, "win.save-all") }
                    self.owner?.pageRunAction(self, "app.quit")
                case "tabn", "tabnext", "bn", "bnext": self.owner?.pageRunAction(self, "win.next-tab")
                case "tabp", "tabprevious", "bp", "bprevious": self.owner?.pageRunAction(self, "win.prev-tab")
                default: return false
                }
                return true
            }
            v.onStatus = { [weak self] s in self?.setStatus(s) }
            v.onModeChange = { [weak self] _ in self?.updateVimCaret() }
            vim = v
            v.reset()
            updateVimCaret()
        } else if !on, vim != nil {
            vim = nil
            textView.blockCaret = false
            setStatus("")
        }
    }

    private func updateVimCaret() {
        textView.blockCaret = vim?.blockCursor ?? false
        textView.updateInsertionPointStateAndRestartTimer(true)
    }

    private func setStatus(_ s: String) {
        statusText = s
        owner?.pageEvent(self, .status)
    }

    // MARK: highlighting

    private func baseAttributes() -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: theme.foreground]
    }

    private func attributes(_ st: TypstStyle) -> [NSAttributedString.Key: Any] {
        guard let s = theme.styles[st] else { return [:] }
        var a: [NSAttributedString.Key: Any] = [:]
        if let c = s.color { a[.foregroundColor] = c }
        if s.bold || s.italic { a[.font] = withTraits(font, bold: s.bold, italic: s.italic) }
        if s.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if let b = s.background { a[.backgroundColor] = b }
        return a
    }

    private func currentStyles() -> [StyledRange] {
        isTypst ? TypstHighlighter.highlight(text) : []
    }

    /// Restyle the whole text.
    func rehighlight() {
        guard let ts = textView.textStorage else { return }
        styled = currentStyles()
        let all = NSRange(location: 0, length: ts.length)
        ts.beginEditing()
        apply(in: all, ts)
        ts.endEditing()
    }

    private func apply(in region: NSRange, _ ts: NSTextStorage) {
        guard region.length > 0 else { return }
        ts.setAttributes(baseAttributes(), range: region)
        if let p = textView.defaultParagraphStyle { ts.addAttribute(.paragraphStyle, value: p, range: region) }
        for s in styled {
            if s.range.location >= NSMaxRange(region) { break }
            let r = NSIntersectionRange(s.range, region)
            if r.length > 0 { ts.addAttributes(attributes(s.style), range: r) }
        }
    }

    /// Restyle after an edit: only the stretch where the styles changed.
    private func highlightEdit(_ ts: NSTextStorage, edited: NSRange, delta: Int) {
        let old = styled
        let new = currentStyles()
        styled = new
        var i = 0
        while i < old.count, i < new.count, old[i] == new[i], NSMaxRange(new[i].range) <= edited.location { i += 1 }
        var j = old.count - 1, k = new.count - 1
        let editEnd = NSMaxRange(edited)
        while j >= i, k >= i {
            let o = old[j], n = new[k]
            let shifted = NSRange(location: o.range.location + delta, length: o.range.length)
            guard o.style == n.style, shifted == n.range, n.range.location >= editEnd else { break }
            j -= 1
            k -= 1
        }
        var start = edited.location, end = editEnd
        if i < new.count, i <= k {
            for n in new[i...k] {
                start = min(start, n.range.location)
                end = max(end, NSMaxRange(n.range))
            }
        }
        if i < old.count, i <= j {
            for o in old[i...j] {
                let s = o.range.location >= edited.location ? o.range.location + delta : o.range.location
                start = min(start, max(0, s))
                end = max(end, s + o.range.length)
            }
        }
        // whole lines, so a style that ends on this line is redrawn
        let lineRange = (ts.string as NSString).lineRange(for: NSRange(location: min(start, ts.length), length: 0))
        start = min(start, lineRange.location)
        end = min(ts.length, max(end, edited.location + edited.length))
        if end > start { apply(in: NSRange(location: start, length: end - start), ts) }
    }

    // MARK: NSTextStorageDelegate

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        let oldLines = cachedIndex?.lineCount
        cachedIndex = nil
        if applyingModelEdit == 0 {
            model.textChanged(in: editedRange, changeInLength: delta)
        }
        // breakpoints move with their lines
        if let oldLines, !breakpoints.isEmpty {
            let d = lineIndex.lineCount - oldLines
            if d != 0 {
                let at = lineIndex.line(of: editedRange.location)
                breakpoints = Breakpoints.shift(breakpoints, editLine: at, atLineStart: lineIndex.lineStart(at) == editedRange.location, delta: d)
                textView.breakpointLines = breakpoints
            }
        }
        if textStorage.length < 400_000 {
            highlightEdit(textStorage, edited: editedRange, delta: delta)
        } else {
            let r = (textStorage.string as NSString).lineRange(for: editedRange)
            textStorage.setAttributes(baseAttributes(), range: r)
        }
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? { undoStack }

    func textDidChange(_ notification: Notification) {
        dirty = true
        changeTimer.schedule { [weak self] in
            self?.flushChanges()
            self?.updateGitMarks()
        }
        if settings.data.autoSave {
            autosaveTimer.schedule { [weak self] in
                guard let self, self.isModified, !self.diskConflict else { return }
                // the window saves it and shows any error; over a version written elsewhere it asks first
                self.owner?.pageEvent(self, self.diskChanged ? .diskChanged : .save)
            }
        }
        updateModified()
        drawDiagnostics()
        gutter.needsDisplay = true
        minimap.needsDisplay = true
        if !findBar.isHidden { findBar.update(keepSelection: true) }
        owner?.pageEvent(self, .textChanged)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let r = textView.selectedRange()
        if !settingSelection, applyingModelEdit == 0 {
            let old = model.primary
            let ins: Int, bound: Int
            if r.length == 0 {
                (ins, bound) = (r.location, r.location)
            } else if old.bound == NSMaxRange(r) {
                (ins, bound) = (r.location, NSMaxRange(r))
            } else {
                (ins, bound) = (NSMaxRange(r), r.location)
            }
            model.primaryChanged(ins: ins, bound: bound)
            vim?.selectionChanged(ins: ins, bound: bound)
        }
        updateBrackets()
        textView.needsDisplay = true
        gutter.needsDisplay = true
        if completion.isVisible { completion.caretMoved() }
        owner?.pageEvent(self, .cursor)
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if completion.isVisible, completion.handle(commandSelector) { return true }
        return false
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        true
    }

    private func updateBrackets() {
        let p = textView.selectedRange()
        var boxes: [Int] = []
        if p.length == 0 {
            let t = text
            for at in [p.location, p.location - 1] where at >= 0 && at < t.length {
                if let m = EditorModel.matchingBracket(t, at) {
                    boxes = [at, m]
                    break
                }
            }
        }
        if boxes != textView.bracketBoxes {
            textView.bracketBoxes = boxes
        }
    }

    @objc private func scrolled() {
        minimap.needsDisplay = true
        hover.close()
    }

    private func setSelection(_ ins: Int, _ bound: Int) {
        model.setPrimary(ins, bound)
    }

    // MARK: keys

    /// A key press on the view, before NSTextView's own handling.
    func handleKey(_ e: NSEvent, equivalent: Bool) -> Bool {
        if KeyNames.modifierCodes.contains(e.keyCode) { return false }
        let flags = e.modifierFlags
        if equivalent && keySeq.isEmpty && !flags.contains(.command) && !flags.contains(.control) { return false }
        if !equivalent, completion.isVisible, completion.handleKey(e) { return true }
        let km = keymap
        let pending = keySeq
        var prefix: [Chord]?
        for chord in KeyNames.chords(e) {
            let seq = pending + [chord]
            switch km.lookup(seq) {
            case let .command(cmd):
                setKeySeq([])
                runCommand(cmd)
                return true
            case .prefix:
                if prefix == nil { prefix = seq }
            case .none:
                break
            }
        }
        if let prefix {
            setKeySeq(prefix)
            return true
        }
        if !pending.isEmpty {
            // unbound continuation of a prefix: swallow it, like Emacs
            setKeySeq([])
            return true
        }
        if equivalent { return false }
        hover.close()
        if let vim, let key = KeyNames.vimKey(e) {
            if e.keyCode == 53 {
                model.clearCarets()
                completion.hide()
            }
            if vim.handle(key) {
                textView.needsDisplay = true
                return true
            }
        }
        if model.hasExtraCarets, multiCaretKey(e) { return true }
        if e.keyCode == 53 {
            completion.hide()
            if model.markActive { model.markActive = false }
            if !findBar.isHidden { hideFind() }
            return true
        }
        return false
    }

    func resetKeySequence() {
        if !keySeq.isEmpty { setKeySeq([]) }
    }

    private func setKeySeq(_ seq: [Chord]) {
        keySeq = seq
        if !keymap.vim {
            let label = seq.map(\.label).joined(separator: " ")
            setStatus(label.isEmpty ? "" : label + " –")
        }
    }

    /// Default handling of motion/deletion keys while there are extra carets.
    private func multiCaretKey(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags
        let opt = f.contains(.option), cmd = f.contains(.command), shift = f.contains(.shift)
        let extend = shift || model.markActive
        var motion: Motion?
        switch e.keyCode {
        case 123: motion = cmd ? .lineStart : opt ? .wordLeft : .left
        case 124: motion = cmd ? .lineEnd : opt ? .wordRight : .right
        case 126: motion = cmd ? .docStart : .up
        case 125: motion = cmd ? .docEnd : .down
        case 115: motion = cmd ? .docStart : .lineStart
        case 119: motion = cmd ? .docEnd : .lineEnd
        case 116: motion = .pageUp
        case 121: motion = .pageDown
        default: break
        }
        if let motion {
            model.moveCarets(motion, extend: extend)
            return true
        }
        switch e.keyCode {
        case 51: model.deleteAtCarets(opt ? .wordLeft : .charLeft)
        case 117: model.deleteAtCarets(opt ? .wordRight : .charRight)
        case 48: model.run(shift ? "edit.outdent" : "edit.indent")
        case 53:
            // let Escape through too (completion, Vim)
            model.clearCarets()
            return false
        default: return false
        }
        return true
    }

    func runCommand(_ cmd: String) {
        if cmd.hasPrefix("win.") || cmd.hasPrefix("app.") {
            owner?.pageRunAction(self, cmd)
            return
        }
        completion.hide()
        if cmd == "edit.undo" || cmd == "edit.redo" {
            if cmd == "edit.undo" { undoAction() } else { redoAction() }
            return
        }
        model.run(cmd)
        textView.needsDisplay = true
    }

    /// Text typed at the caret: completion and its triggers.
    func typed(_ s: String) {
        completion.typed(s)
    }

    // MARK: TextHost

    func replace(_ range: NSRange, with string: String) {
        guard let ts = textView.textStorage else { return }
        let r = NSIntersectionRange(range, NSRange(location: 0, length: ts.length))
        guard textView.shouldChangeText(in: r, replacementString: string) else { return }
        applyingModelEdit += 1
        ts.replaceCharacters(in: r, with: string)
        textView.didChangeText()
        applyingModelEdit -= 1
    }

    func beginEditGroup() {
        textView.breakUndoCoalescing()
        undoStack.beginUndoGrouping()
    }

    func endEditGroup() {
        undoStack.endUndoGrouping()
    }

    func showPrimary(ins: Int, bound: Int) {
        settingSelection = true
        let r = NSRange(location: min(ins, bound), length: abs(ins - bound))
        textView.setSelectedRange(r)
        settingSelection = false
        updateBrackets()
    }

    func caretsChanged() {
        textView.needsDisplay = true
        gutter.needsDisplay = true
        owner?.pageEvent(self, .cursor)
    }

    func scrollToCaret() {
        textView.scrollRangeToVisible(NSRange(location: model.primary.ins, length: 0))
    }

    var tabWidth: Int { max(1, settings.data.tabWidth) }

    var pageLines: Int {
        let lh = textView.layoutManager?.defaultLineHeight(for: font) ?? 16
        return max(1, Int(scrollView.contentView.bounds.height / lh) - 1)
    }

    var lineComment: String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "typ", "js", "json5", "c", "rs", "swift": return "//"
        case "toml", "yml", "yaml", "py", "sh": return "#"
        case "bib", "tex": return "%"
        default: return nil
        }
    }

    var blockComment: (String, String)? {
        switch (path as NSString).pathExtension.lowercased() {
        case "typ", "css", "js", "c", "rs", "swift": return ("/*", "*/")
        case "xml", "svg", "html", "md": return ("<!--", "-->")
        default: return nil
        }
    }

    func setClipboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func clipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    func undo() { undoAction() }
    func redo() { redoAction() }

    private func undoAction() {
        textView.breakUndoCoalescing()
        if undoStack.canUndo { undoStack.undo() }
        model.clearCarets()
    }

    private func redoAction() {
        if undoStack.canRedo { undoStack.redo() }
        model.clearCarets()
    }

    func showMessage(_ s: String) {
        setStatus(s)
        after(2) { [weak self] in
            if self?.statusText == s { self?.setStatus("") }
        }
    }

    func centerOnCaret() {
        center(on: model.primary.ins, fraction: 0.5)
    }

    func showGotoLine() {
        guard let window = textView.window else { return }
        let (l, c) = cursorPosition
        askText(window, title: "Go to Line", message: "Line, or line:column (1-based)", initial: "\(l + 1):\(c + 1)", ok: "Go") { [weak self] s in
            guard let self else { return }
            let parts = s.split(separator: ":").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let line = parts.first ?? nil else { return }
            let col = parts.count > 1 ? (parts[1] ?? 1) : 1
            self.goto(line: max(0, line - 1), column: max(0, col - 1), flash: true)
            self.textView.window?.makeFirstResponder(self.textView)
        }
    }
}
