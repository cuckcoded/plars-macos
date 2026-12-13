import AppKit
import UniformTypeIdentifiers
import PlarsKit
import PlarsCore

/// The window: checks the keymap's accelerators for keys no menu item has
/// (a second chord of an action, such as ⌘= for Zoom In).
final class PlarsWindow: NSWindow {
    weak var owner: MainWindow?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown, let owner else { return false }
        let km = Keymaps.get(Settings.shared.data.keymap)
        for chord in KeyNames.chords(event) {
            if let action = km.action(forAccel: chord) {
                owner.run(action)
                return true
            }
        }
        return false
    }
}

/// One Plars window: a project folder, its open files, tinymist, the
/// preview, the sidebar and the bottom panel.
final class MainWindow: NSWindowController, NSWindowDelegate, PageOwner, NSSplitViewDelegate, NSToolbarDelegate {
    let settings = Settings.shared
    private(set) var projectRoot: String?
    private(set) var lsp: LSPClient?
    private(set) var tinymist: String?
    private(set) var pages: [EditorPage] = []
    private(set) var current: EditorPage?
    private(set) var mainFile: String?
    private(set) var diagnostics: [String: [JSON]] = [:]
    private var breakpoints: [String: Set<Int>] = [:]
    private(set) var previewTask: String?
    private(set) var previewFile: String?
    private var previewMembers: Set<String> = []
    private var previewSeq = 0
    private var scrollTimerArmed = false
    private var scrollPending = false
    private var lastJump: (String, Int)?
    private let outlineTimer = Debouncer(0.6)
    private var bitmapTimerArmed = false
    private var forceClose = false
    private var detached: NSWindow?
    private var universe: UniverseWindow?
    private var treeCut: String?
    private var settingsListener = 0
    private(set) var ready = false

    // views
    let toasts: ToastOverlay
    private let banner = NSView()
    private let bannerLabel = label("tinymist was not found — install it (brew install tinymist) or set its path in Preferences.")
    private let mainSplit = NSSplitView()
    private let rightSplit = NSSplitView()
    private let topSplit = NSSplitView()
    private let sidebarHost = NSView()
    private let sidebarTabs = NSSegmentedControl()
    private let sidebarStack = NSView()
    private(set) var sidebarSelected = "files"
    private let editorArea = NSView()
    let tabBar = TabBar()
    private let editorHost = NSView()
    private var welcome: StatusPage!
    private let recentStack = NSStackView()
    private let bottom = NSView()
    private let panelTabs = NSSegmentedControl()
    private let panelHost = NSView()
    private(set) var panelSelected = "problems"
    private let statusBar = NSView()
    private let compileIcon = NSImageView()
    let compileLabel = label("tinymist starting…", size: NSFont.smallSystemFontSize)
    let problemsButton = NSButton(title: "✖ 0   ⚠ 0", target: nil, action: nil)
    private let gitButton = NSButton(title: "", target: nil, action: nil)
    private let fetchButton = NSButton()
    let statusLabel = label("", size: NSFont.smallSystemFontSize)
    let posLabel = dimLabel("")
    private let langLabel = dimLabel("")
    private var sidebarToggle: NSButton?
    private var previewToggle: NSButton?
    private var debugButton: NSButton?

    // parts
    let preview = PreviewPane()
    private(set) var fileTree: FileTreeView!
    private(set) var outline: OutlineView!
    private(set) var search: ProjectSearchView!
    private(set) var symbols: SymbolLibraryView!
    private(set) var docsIndex: DocsIndexView!
    private(set) var problems: ProblemsPanel!
    private(set) var debugPanel: DebugPanel!
    let logPanel = LogPanel()
    private(set) var git: GitPanel!

    static let sidebarTabsList: [(String, String, String)] = [
        ("files", "Files", "folder"),
        ("outline", "Outline", "list.bullet.indent"),
        ("search", "Search", "magnifyingglass"),
        ("symbols", "Symbols", "character.book.closed"),
        ("docs", "Documentation", "book"),
    ]
    static let panelList: [(String, String, String)] = [
        ("problems", "Problems", "exclamationmark.triangle"),
        ("debug", "Debug", "ladybug"),
        ("log", "tinymist Log", "terminal"),
        ("git", "Git", "arrow.triangle.branch"),
    ]

    init() {
        let w = PlarsWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 880),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        w.title = "Plars"
        w.minSize = NSSize(width: 720, height: 420)
        w.tabbingMode = .disallowed
        w.titlebarAppearsTransparent = false
        let content = NSView()
        w.contentView = content
        toasts = ToastOverlay(host: content)
        super.init(window: w)
        w.owner = self
        w.delegate = self
        w.setFrameAutosaveName("PlarsMainWindow")
        buildParts()
        buildUI()
        settingsListener = settings.connect { [weak self] key in self?.settingChanged(key) }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(appearanceChanged),
                                                            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
        applyPreviewInvert()
        startLSP(root: Paths.home)
        updateTitle()
        updateProblemCounts()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        settings.disconnect(settingsListener)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // MARK: building

    private func buildParts() {
        fileTree = FileTreeView(window: self)
        outline = OutlineView { [weak self] line, character in
            self?.current?.gotoLSP(["line": JSON(line), "character": JSON(character)])
            if let p = self?.current { self?.window?.makeFirstResponder(p.textView) }
        }
        search = ProjectSearchView(window: self)
        symbols = SymbolLibraryView { [weak self] name, glyph in self?.current?.insertSymbol(name: name, glyph: glyph) }
        docsIndex = DocsIndexView { [weak self] url in self?.showDocs(url) }
        problems = ProblemsPanel { [weak self] path, line, character in self?.openLocation(path, line: line, character: character) }
        debugPanel = DebugPanel(window: self)
        git = GitPanel(window: self)
    }

    private func buildUI() {
        guard let window, let content = window.contentView else { return }
        // toolbar
        let tb = NSToolbar(identifier: "PlarsToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        window.toolbar = tb
        window.toolbarStyle = .unified

        // banner
        let bannerButton = button("Preferences…") { NSApp.sendAction(#selector(AppDelegate.showPreferences(_:)), to: nil, from: nil) }
        let bannerRow = hstack([symbolView("exclamationmark.triangle.fill", color: .systemOrange), bannerLabel, spacer(), bannerButton], spacing: 8)
        bannerRow.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.15).cgColor
        fill(banner, with: bannerRow)
        banner.isHidden = true

        // sidebar
        sidebarTabs.segmentCount = MainWindow.sidebarTabsList.count
        sidebarTabs.trackingMode = .selectOne
        sidebarTabs.segmentStyle = .texturedRounded
        for (i, t) in MainWindow.sidebarTabsList.enumerated() {
            sidebarTabs.setImage(symbol(t.2, t.1), forSegment: i)
            sidebarTabs.setToolTip(t.1, forSegment: i)
            sidebarTabs.setWidth(32, forSegment: i)
        }
        sidebarTabs.selectedSegment = 0
        sidebarTabs.onAction { [weak self] in
            guard let self else { return }
            self.showSidebarTab(MainWindow.sidebarTabsList[self.sidebarTabs.selectedSegment].0)
        }
        let sideTop = hstack([sidebarTabs], spacing: 0)
        sideTop.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        let sideCol = NSStackView(views: [sideTop, sidebarStack])
        sideCol.orientation = .vertical
        sideCol.spacing = 0
        sideCol.alignment = .centerX
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false
        let sideBG = NSVisualEffectView()
        sideBG.material = .sidebar
        sideBG.blendingMode = .behindWindow
        fill(sidebarHost, with: sideBG)
        fill(sidebarHost, with: sideCol)
        sidebarStack.widthAnchor.constraint(equalTo: sideCol.widthAnchor).isActive = true
        showSidebarTab("files")
        applySidebarTabs()

        // editor area
        welcome = StatusPage(icon: "doc.text", title: "Welcome to Plars", detail: "A Typst editor for macOS, powered by tinymist")
        let openFolder = button("Open Folder…") { [weak self] in self?.chooseFolder() }
        openFolder.keyEquivalent = "\r"
        let openFile = button("Open File…") { [weak self] in self?.chooseFile() }
        let fromTemplate = button("From Template…") { [weak self] in self?.showUniverse(.templates) }
        welcome.extra.addArrangedSubview(hstack([openFolder, openFile, fromTemplate], spacing: 8))
        let recentTitle = label("Recent Projects", weight: .semibold)
        recentStack.orientation = .vertical
        recentStack.alignment = .leading
        recentStack.spacing = 2
        welcome.extra.addArrangedSubview(recentTitle)
        welcome.extra.addArrangedSubview(recentStack)
        welcome.extra.setCustomSpacing(18, after: welcome.extra.arrangedSubviews[0])
        refreshRecent()
        tabBar.onSelect = { [weak self] i in self?.select(index: i) }
        tabBar.onClose = { [weak self] i in
            guard let self, i < self.pages.count else { return }
            self.close(page: self.pages[i])
        }
        tabBar.onMove = { [weak self] from, to in self?.moveTab(from: from, to: to) }
        for v in [tabBar, editorHost] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            editorArea.addSubview(v)
        }
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: editorArea.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 30),
            editorHost.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            editorHost.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor),
            editorHost.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
            editorHost.bottomAnchor.constraint(equalTo: editorArea.bottomAnchor),
        ])
        fill(editorHost, with: welcome)

        // preview
        preview.onLock = { [weak self] on in
            guard let self else { return }
            let target = on ? (self.previewFile ?? self.previewTarget()) : nil
            self.setMainFile(target, fromButton: true)
        }
        preview.onFollow = { [weak self] on in
            guard let self else { return }
            if self.settings.data.followCursor != on { self.settings.set("follow_cursor") { $0.followCursor = on } }
            self.lastJump = nil
            self.syncPreviewCursor()
        }
        preview.onDetach = { [weak self] in self?.toggleDetach() }
        preview.onReload = { [weak self] in self?.reloadPreview() }
        preview.pages.onJump = { [weak self] path, line, column in
            guard let self else { return }
            self.previewMembers.insert(Paths.canonical(path))
            if let p = self.openFile(path) {
                p.goto(line: line, column: column, flash: true)
                self.window?.makeFirstResponder(p.textView)
            }
        }
        preview.followButton.state = settings.data.followCursor ? .on : .off

        // bottom panel
        panelTabs.segmentCount = MainWindow.panelList.count
        panelTabs.trackingMode = .selectOne
        panelTabs.segmentStyle = .rounded
        for (i, t) in MainWindow.panelList.enumerated() {
            panelTabs.setLabel(t.1, forSegment: i)
            panelTabs.setImage(symbol(t.2, t.1, size: 11), forSegment: i)
            panelTabs.setImageScaling(.scaleProportionallyDown, forSegment: i)
        }
        panelTabs.selectedSegment = 0
        panelTabs.onAction { [weak self] in
            guard let self else { return }
            self.selectPanel(MainWindow.panelList[self.panelTabs.selectedSegment].0)
        }
        let closePanel = iconButton("xmark", "Hide panel") { [weak self] in self?.setPanelVisible(false) }
        let pbar = hstack([panelTabs, spacer(), closePanel], spacing: 6)
        pbar.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        let bcol = NSStackView(views: [separator(), pbar, panelHost])
        bcol.orientation = .vertical
        bcol.spacing = 0
        bcol.alignment = .leading
        for v in [pbar, panelHost] { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalTo: bcol.widthAnchor).isActive = true }
        fill(bottom, with: bcol)
        selectPanel("problems")

        // splits
        topSplit.isVertical = true
        topSplit.dividerStyle = .thin
        topSplit.addArrangedSubview(editorArea)
        topSplit.addArrangedSubview(preview.view)
        topSplit.setHoldingPriority(.init(250), forSubviewAt: 0)
        topSplit.setHoldingPriority(.init(260), forSubviewAt: 1)
        rightSplit.isVertical = false
        rightSplit.dividerStyle = .thin
        rightSplit.addArrangedSubview(topSplit)
        rightSplit.addArrangedSubview(bottom)
        rightSplit.setHoldingPriority(.init(250), forSubviewAt: 0)
        rightSplit.setHoldingPriority(.init(270), forSubviewAt: 1)
        mainSplit.isVertical = true
        mainSplit.dividerStyle = .thin
        mainSplit.delegate = self
        mainSplit.addArrangedSubview(sidebarHost)
        mainSplit.addArrangedSubview(rightSplit)
        mainSplit.setHoldingPriority(.init(270), forSubviewAt: 0)
        mainSplit.setHoldingPriority(.init(250), forSubviewAt: 1)
        sidebarHost.isHidden = true
        bottom.isHidden = true

        // status bar
        compileIcon.image = symbol("checkmark.circle", "Status")
        compileIcon.contentTintColor = .secondaryLabelColor
        compileLabel.textColor = .secondaryLabelColor
        problemsButton.bezelStyle = .inline
        problemsButton.isBordered = false
        problemsButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        problemsButton.toolTip = "Show problems"
        problemsButton.onAction { [weak self] in self?.showPanel("problems", toggle: true) }
        gitButton.bezelStyle = .inline
        gitButton.isBordered = false
        gitButton.image = symbol("arrow.triangle.branch", "Git", size: 11)
        gitButton.imagePosition = .imageLeading
        gitButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        gitButton.toolTip = "Show the Git panel"
        gitButton.isHidden = true
        gitButton.onAction { [weak self] in self?.showPanel("git", toggle: true) }
        fetchButton.bezelStyle = .inline
        fetchButton.isBordered = false
        fetchButton.image = symbol("arrow.down.circle", "Fetch", size: 11)
        fetchButton.toolTip = "Fetch from all remotes"
        fetchButton.isHidden = true
        fetchButton.onAction { [weak self] in self?.git.fetch() }
        statusLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        let srow = hstack([compileIcon, compileLabel, problemsButton, gitButton, fetchButton, statusLabel, spacer(), posLabel, langLabel], spacing: 12)
        srow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        fill(statusBar, with: srow)

        // the whole
        let col = NSStackView(views: [banner, mainSplit, separator(), statusBar])
        col.orientation = .vertical
        col.spacing = 0
        col.alignment = .leading
        for v in [banner, mainSplit, statusBar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }
        statusBar.heightAnchor.constraint(equalToConstant: 24).isActive = true
        col.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            col.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            col.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            col.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        if window.frameAutosaveName.isEmpty || !window.setFrameUsingName(window.frameAutosaveName) { window.center() }
        DispatchQueue.main.async { self.initialSplitPositions() }
    }

    private func initialSplitPositions() {
        mainSplit.layoutSubtreeIfNeeded()
        let w = rightSplit.frame.width
        topSplit.setPosition(max(360, w * 0.52), ofDividerAt: 0)
        rightSplit.setPosition(max(200, rightSplit.frame.height - 230), ofDividerAt: 0)
        if !sidebarHost.isHidden { mainSplit.setPosition(260, ofDividerAt: 0) }
    }

    private func symbolView(_ name: String, color: NSColor) -> NSImageView {
        let v = NSImageView(image: symbol(name, "") ?? NSImage())
        v.contentTintColor = color
        return v
    }

    // MARK: toolbar

    private static let tbSidebar = NSToolbarItem.Identifier("sidebar")
    private static let tbNew = NSToolbarItem.Identifier("new")
    private static let tbDebug = NSToolbarItem.Identifier("debug")
    private static let tbExport = NSToolbarItem.Identifier("export")
    private static let tbPreview = NSToolbarItem.Identifier("preview")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [MainWindow.tbSidebar, MainWindow.tbNew, .flexibleSpace, MainWindow.tbDebug, MainWindow.tbExport, MainWindow.tbPreview]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func menuItem(_ title: String, image: String, items: [(String, String)]) -> NSToolbarItem {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            let menu = NSMenu()
            for (t, action) in items {
                if t == "-" { menu.addItem(.separator()); continue }
                let mi = NSMenuItem(title: t, action: #selector(performAction(_:)), keyEquivalent: "")
                mi.representedObject = action
                mi.target = self
                menu.addItem(mi)
            }
            item.menu = menu
            item.image = symbol(image, title)
            item.label = title
            item.toolTip = title
            item.showsIndicator = true
            return item
        }
        switch id {
        case MainWindow.tbSidebar:
            let b = toggleButton("sidebar.left", "Toggle sidebar (\(accelLabel("win.toggle-sidebar")))") { [weak self] on in self?.setSidebarVisible(on) }
            sidebarToggle = b
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = b
            item.label = "Sidebar"
            return item
        case MainWindow.tbNew:
            return menuItem("New / Open", image: "plus", items: [("New File…", "win.new-file"), ("New Project from Template…", "win.new-project"),
                                                              ("Open File…", "win.open-file"), ("Open Folder…", "win.open-folder")])
        case MainWindow.tbDebug:
            let b = iconButton("play.fill", "Debug current document (F5)") { [weak self] in self?.run("win.debug-continue") }
            debugButton = b
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = b
            item.label = "Debug"
            return item
        case MainWindow.tbExport:
            return menuItem("Export", image: "square.and.arrow.up", items: [("Export PDF", "win.export::pdf"), ("Export PDF As…", "win.export-as"),
                                                                       ("Export PNG", "win.export::png"), ("Export SVG", "win.export::svg"),
                                                                       ("Export HTML", "win.export::html"), ("Export Markdown", "win.export::markdown")])
        case MainWindow.tbPreview:
            let b = toggleButton("rectangle.split.2x1", "Toggle live preview (\(accelLabel("win.toggle-preview")))", on: true) { [weak self] on in
                self?.setPreviewVisible(on)
            }
            previewToggle = b
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = b
            item.label = "Preview"
            return item
        default: return nil
        }
    }

    private func accelLabel(_ action: String) -> String {
        Keymaps.get(settings.data.keymap).accel(for: action).first?.label ?? ""
    }

    // MARK: actions

    @objc func performAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, let action = item.representedObject as? String { run(action) }
    }

    /// Runs a `win.*` action (or `app.*`, via the app); also editor commands.
    func run(_ action: String) {
        if action.hasPrefix("app.") {
            (NSApp.delegate as? AppDelegate)?.run(action)
            return
        }
        guard action.hasPrefix("win.") else {
            current?.runCommand(action)
            return
        }
        let name = String(action.dropFirst(4))
        if name.hasPrefix("export::") {
            export(String(name.dropFirst(8)))
            return
        }
        switch name {
        case "open-folder": chooseFolder()
        case "open-file": chooseFile()
        case "new-file": newEntry(dir: defaultNewDir(), folder: false)
        case "new-project": showUniverse(.templates)
        case "universe": showUniverse(.all)
        case "save": if let p = current { save(p) }
        case "save-all": saveAll()
        case "reload": current?.reload()
        case "close-tab": if let p = current { close(page: p) }
        case "find": current?.showFind(replace: false)
        case "replace": current?.showFind(replace: true)
        case "find-project": showProjectSearch()
        case "format": formatDocument()
        case "goto-definition": gotoDefinition()
        case "goto-line": current?.showGotoLine()
        case "toggle-sidebar": setSidebarVisible(sidebarHost.isHidden)
        case "toggle-panel": setPanelVisible(bottom.isHidden)
        case "toggle-preview": setPreviewVisible(!(previewToggle?.state == .on))
        case "export-as": exportPDFAs()
        case "docs": showDocs(Plars.docsURL)
        case "git": if settings.data.gitEnabled { showPanel("git", toggle: true) }
        case "problems": showPanel("problems", toggle: true)
        case "log": showPanel("log", toggle: true)
        case "debug": showPanel("debug", toggle: true)
        case "restart-lsp": startLSP(root: projectRoot ?? Paths.home)
        case "zoom-in": settings.set("font_size") { $0.fontSize = min(48, $0.fontSize + 1) }
        case "zoom-out": settings.set("font_size") { $0.fontSize = max(6, $0.fontSize - 1) }
        case "toggle-breakpoint": current?.toggleBreakpoint()
        case "debug-continue":
            showPanel("debug", toggle: false)
            debugPanel.startOrContinue()
        case "debug-stop": debugPanel.stop()
        case "debug-next": debugPanel.step("next")
        case "debug-in": debugPanel.step("stepIn")
        case "debug-out": debugPanel.step("stepOut")
        case "shortcuts": ShortcutsWindow.show()
        case "next-tab": cycleTab(forward: true)
        case "prev-tab": cycleTab(forward: false)
        default: NSSound.beep()
        }
    }

    private func cycleTab(forward: Bool) {
        guard let cur = current, let i = pages.firstIndex(where: { $0 === cur }), pages.count > 1 else { return }
        select(index: (i + (forward ? 1 : pages.count - 1)) % pages.count)
    }

    // MARK: PageOwner

    func pageEvent(_ page: EditorPage, _ ev: PageEvent) {
        switch ev {
        case .modified:
            updateTabs()
            updateTitle()
        case .cursor: cursorMoved(page)
        case .save: save(page)
        case .diskChanged: checkDiskChanges()
        case .textChanged:
            if page === current { outlineTimer.schedule { [weak self] in self?.refreshOutline() } }
            scheduleBitmapCompile()
        case .breakpoint:
            breakpoints[page.path] = page.breakpoints
            debugPanel.sendBreakpoints(path: page.path)
        case .status:
            if page === current { statusLabel.stringValue = page.statusText }
        case .focused: break
        }
    }

    func pageRunAction(_ page: EditorPage, _ action: String) { run(action) }
    func pageGotoDefinition(_ page: EditorPage) { gotoDefinition() }
    func pageFocused(_ page: EditorPage) {}

    // MARK: LSP

    func startLSP(root: String) {
        if let old = lsp {
            for p in pages { p.detachLSP() }
            killPreview(with: old)
            old.stop()
            lsp = nil
        }
        ready = false
        diagnostics.removeAll()
        problems.clear()
        for p in pages { p.setDiagnostics([]) }
        updateProblemCounts()
        let tm = Project.findTinymist(configured: settings.data.tinymistPath)
        tinymist = tm
        banner.isHidden = tm != nil
        guard let tm else {
            compileLabel.stringValue = "tinymist not found"
            compileIcon.image = symbol("exclamationmark.triangle", "Warning")
            compileIcon.contentTintColor = .systemOrange
            if bitmapPreview { updatePreview() } else {
                preview.showMessage("No Preview", "tinymist is required for its live preview. Install it, or turn on the built-in renderer in Preferences.")
            }
            return
        }
        do {
            let l = try LSPClient(tinymist: tm, root: root) { [weak self] ev in self?.lspEvent(ev) }
            lsp = l
            compileLabel.stringValue = "tinymist starting…"
            compileIcon.image = symbol("hourglass", "Starting")
            compileIcon.contentTintColor = .secondaryLabelColor
            for p in pages { p.attachLSP(l) }
        } catch {
            toast("Could not start tinymist: \(error)")
        }
    }

    private func lspEvent(_ ev: LSPEvent) {
        switch ev {
        case .ready:
            ready = true
            compileLabel.stringValue = "Ready"
            compileIcon.image = symbol("checkmark.circle", "Ready")
            if let main = mainFile, let lsp { lsp.command("tinymist.pinMain", [JSON(main)]) { _ in } }
            updatePreview()
            refreshOutline()
        case let .exit(code):
            // the pages would otherwise keep talking to the dead client
            for p in pages { p.detachLSP() }
            lsp = nil
            previewTask = nil
            ready = false
            compileIcon.image = symbol("xmark.octagon", "Error")
            compileIcon.contentTintColor = .systemRed
            compileLabel.stringValue = "tinymist exited (\(code)) — restart it from the Tools menu"
            log("[plars] tinymist exited with status \(code)")
        case let .log(line): log(line)
        case let .diagnostics(uri, diags):
            problems.set(uri: uri, diagnostics: diags)
            if let path = Paths.path(fromURI: uri), let p = findPage(path) { p.setDiagnostics(diags) }
            diagnostics[uri] = diags
            updateProblemCounts()
        case let .showDocument(params): showDocument(params)
        case let .notification(method, params): notification(method, params)
        }
    }

    func log(_ line: String) {
        if ProcessInfo.processInfo.environment["PLARS_DEBUG"] != nil { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        logPanel.append(line)
    }

    private func updateProblemCounts() {
        let (errors, warnings) = problems.counts()
        // tinymist 0.15 doesn't send tinymist/compileStatus to generic clients,
        // so the status follows diagnostics once the server is up
        if lsp != nil, ready {
            compileIcon.image = symbol(errors > 0 ? "xmark.octagon" : "checkmark.circle", "Status")
            compileIcon.contentTintColor = errors > 0 ? .systemRed : .systemGreen
            compileLabel.stringValue = errors > 0 ? "Compile error" : "Compiled"
        }
        problemsButton.title = "✖ \(errors)   ⚠ \(warnings)"
        let n = errors + warnings
        if let i = MainWindow.panelList.firstIndex(where: { $0.0 == "problems" }) {
            panelTabs.setLabel(n > 0 ? "Problems (\(n))" : "Problems", forSegment: i)
        }
    }

    private func notification(_ method: String, _ params: JSON) {
        switch method {
        case "tinymist/compileStatus":
            switch params["status"].str {
            case "Compiling":
                compileIcon.image = symbol("arrow.triangle.2.circlepath", "Compiling")
                compileLabel.stringValue = "Compiling…"
            case "CompileSuccess":
                compileIcon.image = symbol("checkmark.circle", "Compiled")
                compileIcon.contentTintColor = .systemGreen
                var bits = ["Compiled"]
                if let n = params["pageCount"].int { bits.append("\(n) page\(n == 1 ? "" : "s")") }
                if let n = params["wordsCount"]["wordsCount"].int { bits.append("\(n) words") }
                compileLabel.stringValue = bits.joined(separator: " · ")
            case "CompileError":
                compileIcon.image = symbol("xmark.octagon", "Error")
                compileIcon.contentTintColor = .systemRed
                compileLabel.stringValue = "Compile error"
            default: break
            }
        case "tinymist/preview/scrollSource": jumpFromPreview(params)
        case "tinymist/preview/dispose":
            if previewTask == params["taskId"].string { previewTask = nil }
        default: log("[plars] notification \(method): \(params.serialized())")
        }
    }

    private func showDocument(_ params: JSON) {
        let uri = params["uri"].str
        if let path = Paths.path(fromURI: uri), Paths.isFile(path) {
            // tinymist uses showDocument for clicks in the preview
            previewMembers.insert(Paths.canonical(path))
            if let p = openFile(path), params["selection"]["start"] != .null {
                p.gotoLSP(params["selection"]["start"])
            }
        } else if params["external"].bool == true, let u = URL(string: uri) {
            openLink(u)
        }
    }

    /// Click in the preview → put the caret at the matching source location.
    private func jumpFromPreview(_ params: JSON) {
        guard let path = params["filepath"].string ?? params["uri"].string.flatMap(Paths.path(fromURI:)) else { return }
        let start = params["start"]
        guard start != .null else { return }
        let line: Int, col: Int
        if let a = start.array {
            line = a.first?.int ?? 0
            col = a.count > 1 ? a[1].int ?? 0 : 0
        } else {
            line = start["line"].int ?? 0
            col = start["character"].int ?? 0
        }
        previewMembers.insert(Paths.canonical(path))
        if let p = openFile(path) {
            p.gotoLSP(["line": JSON(line), "character": JSON(col)])
            window?.makeFirstResponder(p.textView)
        }
    }

    // MARK: files

    func chooseFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose a Typst project folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] r in
            if r == .OK, let url = panel.url { self?.openFolder(url.path, openMain: true) }
        }
    }

    func chooseFile() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.message = "Open File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if let root = projectRoot { panel.directoryURL = URL(fileURLWithPath: root) }
        panel.beginSheetModal(for: window) { [weak self] r in
            guard let self, r == .OK, let url = panel.url else { return }
            if self.projectRoot == nil { self.openFolder(Paths.parent(url.path), openMain: false) }
            self.openFile(url.path)
        }
    }

    func openFolder(_ path: String, openMain: Bool) {
        let path = Paths.canonical(path)
        if projectRoot == path { return }
        projectRoot = path
        problems.projectRoot = path
        settings.addRecent(path)
        refreshRecent()
        fileTree.setRoot(path)
        search.setRoot(path)
        git.setDir(path)
        setSidebarVisible(true)
        mainFile = nil
        preview.lockButton.state = .off
        preview.lockChanged()
        startLSP(root: path)
        updateTitle()
        if openMain, current == nil, let main = Project.guessMain(path) { openFile(main) }
    }

    func findPage(_ path: String) -> EditorPage? {
        let c = Paths.canonical(path)
        return pages.first { $0.path == c || $0.path == path }
    }

    @discardableResult
    func openFile(_ path: String) -> EditorPage? {
        let path = Paths.canonical(path)
        if let p = findPage(path) {
            select(page: p)
            return p
        }
        guard Paths.isFile(path) else {
            toast("File not found: \(Paths.tilde(path))")
            return nil
        }
        guard let data = FileManager.default.contents(atPath: path), String(data: data, encoding: .utf8) != nil else {
            toast("\(Paths.basename(path)) is not a text file")
            return nil
        }
        let page = EditorPage(path: path)
        page.owner = self
        page.setBreakpoints(Array(breakpoints[path] ?? []))
        if let d = diagnostics[Paths.uri(path)] { page.setDiagnostics(d) }
        page.attachLSP(lsp)
        git.loadBase(page)
        if let cur = current, let i = pages.firstIndex(where: { $0 === cur }) {
            pages.insert(page, at: i + 1)
        } else {
            pages.append(page)
        }
        select(page: page)
        DispatchQueue.main.async { self.window?.makeFirstResponder(page.textView) }
        return page
    }

    func openLocation(_ path: String, line: Int, character: Int) {
        if let p = openFile(path) {
            p.gotoLSP(["line": JSON(line), "character": JSON(character)])
            window?.makeFirstResponder(p.textView)
        }
    }

    func openAndSelect(_ path: String, line: Int, start: Int, end: Int) {
        if let p = openFile(path) {
            p.goto(line: line, column: end, selectTo: (line, start))
            window?.makeFirstResponder(p.textView)
        }
    }

    /// Save `page`. If the file changed on disk since it was loaded or saved
    /// (another app wrote it while this window stayed in front, so nobody
    /// was told), ask before replacing that version. `done` gets whether the
    /// page ended up with no unsaved changes; with no conflict it runs at once.
    func save(_ page: EditorPage, then done: ((Bool) -> Void)? = nil) {
        guard page.diskChanged || page.diskConflict else {
            done?(write(page))
            return
        }
        confirmOverwrite(page) { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .overwrite: done?(self.write(page))
            case .revert:
                page.reload()
                done?(!page.isModified)
            case .cancel: done?(false)
            }
        }
    }

    private func write(_ page: EditorPage) -> Bool {
        defer { git.refresh() }
        do {
            try page.save()
            return true
        } catch {
            NSLog("Could not save %@: %@", page.path, "\(error)")
            toast("Could not save \(page.title): \(error.localizedDescription)")
            return false
        }
    }

    /// Save `list` one after another, stopping at the first that isn't saved.
    func save(each list: [EditorPage], then done: @escaping (Bool) -> Void) {
        guard let first = list.first else { return done(true) }
        save(first) { [weak self] ok in
            guard ok, let self else { return done(false) }
            self.save(each: Array(list.dropFirst()), then: done)
        }
    }

    func saveAll(then done: ((Bool) -> Void)? = nil) {
        save(each: pages.filter(\.isModified)) { done?($0) }
    }

    enum OverwriteChoice { case overwrite, revert, cancel }

    /// The smoke test answers the "changed on disk" question itself.
    var smokeOverwriteAnswer: OverwriteChoice?

    private func confirmOverwrite(_ page: EditorPage, _ done: @escaping (OverwriteChoice) -> Void) {
        if let answer = smokeOverwriteAnswer { return done(answer) }
        let alert = NSAlert()
        alert.messageText = "“\(page.title)” changed on disk"
        alert.informativeText = "Another app changed it since Plars opened or last saved it. Saving replaces that version with yours; reverting discards your changes."
        alert.addButton(withTitle: "Save Anyway")
        alert.addButton(withTitle: "Cancel")
        let revert = alert.addButton(withTitle: "Revert to Disk")
        revert.hasDestructiveAction = true
        let handle = { (r: NSApplication.ModalResponse) in
            switch r {
            case .alertFirstButtonReturn: done(.overwrite)
            case .alertThirdButtonReturn: done(.revert)
            default: done(.cancel)
            }
        }
        // after the sheet that may have led here (Save Changes?) has gone
        DispatchQueue.main.async { [weak self] in
            if let window = self?.window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
        }
    }

    private func select(index: Int) {
        guard index >= 0, index < pages.count else { return }
        select(page: pages[index])
    }

    func select(page: EditorPage) {
        if current !== page {
            current?.completion.hide()
            current?.hover.close()
            for v in editorHost.subviews { v.removeFromSuperview() }
            current = page
            fill(editorHost, with: page.view)
        }
        tabSwitched()
    }

    private func tabSwitched() {
        updateTabs()
        if let p = current {
            statusLabel.stringValue = p.statusText
            langLabel.stringValue = MainWindow.language(p.path)
            cursorMoved(p)
        } else {
            for v in editorHost.subviews { v.removeFromSuperview() }
            fill(editorHost, with: welcome)
            refreshRecent()
            posLabel.stringValue = ""
            langLabel.stringValue = ""
            statusLabel.stringValue = ""
        }
        updateTitle()
        fileTree.reveal(current?.path)
        updatePreview()
        refreshOutline()
    }

    static func language(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "typ": return "Typst"
        case "bib": return "BibTeX"
        case "yml", "yaml": return "YAML"
        case "toml": return "TOML"
        case "md": return "Markdown"
        case "json": return "JSON"
        case "csv": return "CSV"
        case "xml", "svg": return "XML"
        case "html": return "HTML"
        default: return "Plain Text"
        }
    }

    func updateTabs() {
        tabBar.setTabs(pages.map { TabBar.Tab(title: $0.title, tooltip: Paths.tilde($0.path), modified: $0.isModified) },
                       selected: current.flatMap { c in pages.firstIndex { $0 === c } })
    }

    private func moveTab(from: Int, to: Int) {
        guard from != to, from < pages.count, to < pages.count else { return }
        let p = pages.remove(at: from)
        pages.insert(p, at: to)
        updateTabs()
    }

    func close(page: EditorPage, then: ((Bool) -> Void)? = nil) {
        let finish = { [weak self] (ok: Bool) in
            guard let self else { return }
            if ok {
                page.detachLSP()
                page.completion.hide()
                page.hover.close()
                if !page.breakpoints.isEmpty { self.breakpoints[page.path] = page.breakpoints }
                let i = self.pages.firstIndex { $0 === page } ?? 0
                self.pages.removeAll { $0 === page }
                if self.current === page {
                    self.current = nil
                    page.view.removeFromSuperview()
                    if !self.pages.isEmpty {
                        self.select(page: self.pages[min(i, self.pages.count - 1)])
                    } else {
                        self.tabSwitched()
                    }
                } else {
                    self.updateTabs()
                }
            }
            then?(ok)
        }
        if page.isModified { confirmUnsaved([page], finish) } else { finish(true) }
    }

    func confirmUnsaved(_ list: [EditorPage], _ done: @escaping (Bool) -> Void) {
        let names = list.map(\.title).joined(separator: ", ")
        let alert = NSAlert()
        alert.messageText = "Save Changes?"
        alert.informativeText = "\(names) \(list.count == 1 ? "has" : "have") unsaved changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Discard")
        discard.hasDestructiveAction = true
        let handle = { [weak self] (r: NSApplication.ModalResponse) in
            guard let self else { return }
            switch r {
            case .alertFirstButtonReturn:
                self.save(each: list) { ok in done(ok && !list.contains { $0.isModified }) }
            case .alertThirdButtonReturn: done(true)
            default: done(false)
            }
        }
        if let window, smokeAnswers == nil {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(smokeAnswers ?? .alertThirdButtonReturn)
        }
    }

    /// The smoke test answers dialogs itself.
    var smokeAnswers: NSApplication.ModalResponse?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let dirty = pages.filter(\.isModified)
        if !dirty.isEmpty && !forceClose {
            confirmUnsaved(dirty) { [weak self] ok in
                if ok {
                    self?.forceClose = true
                    self?.window?.close()
                }
            }
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        shutdown()
        (NSApp.delegate as? AppDelegate)?.windowClosed(self)
    }

    /// Stop tinymist and the debugger. `quitting` waits (briefly) for them to
    /// exit, since nothing scheduled for later runs once the app quits.
    func shutdown(quitting: Bool = false) {
        debugPanel.stop(waiting: quitting)
        if let l = lsp {
            killPreview(with: l)
            l.stop(waiting: quitting)
            lsp = nil
        }
        for p in pages {
            p.completion.hide()
            p.hover.close()
        }
        detached?.close()
        detached = nil
        universe?.window?.close()
    }

    var hasUnsaved: Bool { pages.contains { $0.isModified } }
    var unsavedPages: [EditorPage] { pages.filter(\.isModified) }

    func windowDidBecomeKey(_ notification: Notification) {
        checkDiskChanges()
        // pick up images and other files edited elsewhere
        scheduleBitmapCompile()
        fileTree.refresh()
        git.refresh()
    }

    /// The file tree saw a file change: Git's status may have too.
    func filesChanged() {
        git?.refreshSoon()
    }

    /// Git's state changed: recolour the file tree and, when HEAD moved,
    /// reload what the editors' change bars compare against.
    func gitStatusChanged(headMoved: Bool) {
        // the Git panel reports its first state while the window is still being built
        guard let git, let fileTree else { return }
        fileTree.setGitClasses(git.fileClasses())
        let summary = git.summary()
        gitButton.isHidden = summary == nil
        fetchButton.isHidden = summary == nil
        gitButton.title = summary ?? ""
        if headMoved { for p in pages { git.loadBase(p) } }
    }

    private func applyGitSetting() {
        let on = settings.data.gitEnabled
        if let i = MainWindow.panelList.firstIndex(where: { $0.0 == "git" }) { panelTabs.setEnabled(on, forSegment: i) }
        if !on, panelSelected == "git" { selectPanel("problems") }
        git.setEnabled(on)
    }

    func checkDiskChanges() {
        guard window?.isKeyWindow ?? false else { return }
        for page in pages {
            guard page.takeDiskChange() else { continue }
            if !page.isModified {
                page.reload()
            } else {
                page.diskConflict = true
                toasts.show("\(page.title) changed on disk", button: "Reload", timeout: 8) { page.reload() }
            }
        }
    }

    private func defaultNewDir() -> String? {
        guard let root = projectRoot else { return nil }
        if let p = current, Paths.isInside(p.path, root) { return Paths.parent(p.path) }
        return root
    }

    func newEntry(dir: String?, folder: Bool) {
        guard let dir else {
            toast("Open a project folder first")
            chooseFolder()
            return
        }
        askText(window, title: folder ? "New Folder" : "New File", initial: folder ? "folder" : "untitled.typ", ok: "Create", selectStem: true) { [weak self] name in
            guard let self else { return }
            // "sub/new.typ" makes the folder too; ".." would leave this one
            guard Files.isValidRelativePath(name) else {
                self.toast("“\(name)” isn’t a valid name")
                return
            }
            let path = Paths.join(dir, name)
            if Paths.exists(path) {
                self.toast("\(name) already exists")
                return
            }
            do {
                if folder {
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                    self.fileTree.refresh()
                    self.fileTree.reveal(path)
                } else {
                    try FileManager.default.createDirectory(atPath: Paths.parent(path), withIntermediateDirectories: true)
                    guard FileManager.default.createFile(atPath: path, contents: Data()) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.fileTree.refresh()
                    self.openFile(path)
                }
            } catch {
                self.toast(error.localizedDescription)
            }
        }
    }

    func treeAction(_ action: String, path: String) {
        switch action {
        case "new-file": newEntry(dir: path, folder: false)
        case "new-folder": newEntry(dir: path, folder: true)
        case "set-main": setMainFile(path, fromButton: false)
        case "open": openFile(path)
        case "open-external": openExternally(URL(fileURLWithPath: path))
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        case "copy-path":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        case "trash":
            // the file, or every open file inside the folder
            let open = pages.filter { Paths.isInside($0.path, path) || $0.path == path }
            let dirty = open.filter(\.isModified)
            let trash = { [weak self] (ok: Bool) in
                guard let self, ok else { return }
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                } catch {
                    self.toast(error.localizedDescription)
                    return
                }
                for p in open {
                    p.markSaved()
                    self.close(page: p)
                }
                self.fileTree.refresh()
            }
            if dirty.isEmpty {
                confirm(window, title: "Move \(Paths.basename(path)) to the Trash?", message: "You can restore it from the Trash in Finder.",
                        ok: "Move to Trash", destructive: true, trash)
            } else {
                confirmUnsaved(dirty, trash)
            }
        case "copy", "cut":
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
            treeCut = action == "cut" ? path : nil
        case "paste":
            let pb = NSPasteboard.general
            guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else {
                toast("No files to paste")
                return
            }
            let srcs = urls.map(\.path)
            let cut = treeCut != nil && srcs == [treeCut!]
            treeCut = nil
            transfer(srcs, into: Paths.isDirectory(path) ? path : Paths.parent(path), move: cut)
            if cut { pb.clearContents() }
        case "rename":
            askText(window, title: "Rename", initial: Paths.basename(path), ok: "Rename", selectStem: true) { [weak self] name in
                guard let self else { return }
                guard Files.isValidName(name) else {
                    self.toast("“\(name)” isn’t a valid name")
                    return
                }
                let new: String
                do { new = try Files.renameEntry(path, to: name) } catch let e as CocoaError where e.code == .fileWriteFileExists {
                    self.toast("\(name) already exists")
                    return
                } catch {
                    self.toast(error.localizedDescription)
                    return
                }
                if new == path { return }
                self.followMove(path, new)
                self.fileTree.refresh()
                if self.current?.path == new { self.fileTree.reveal(new) }
            }
        default: break
        }
    }

    /// Point open tabs and the main file at `old`, or inside it, to where it moved.
    private func followMove(_ old: String, _ new: String) {
        func to(_ p: String) -> String? {
            if p == old { return new }
            if Paths.isInside(p, old) { return Paths.join(new, String(p.dropFirst(old.count + 1))) }
            return nil
        }
        for page in pages {
            guard let dest = to(page.path) else { continue }
            let l = page.lsp
            page.detachLSP()
            page.setPath(dest)
            page.attachLSP(l)
        }
        if let m = mainFile, let dest = to(m) { setMainFile(dest, fromButton: false) }
        updateTabs()
        updateTitle()
    }

    /// Copy or move `srcs` into folder `dir`. A copy next to a namesake gets
    /// a free name; a move never replaces anything.
    func transfer(_ srcs: [String], into dir: String, move: Bool) {
        var last: String?
        for src in srcs {
            let name = Paths.basename(src)
            if move && (dir == src || Paths.parent(src) == dir) { continue }
            if dir == src || Paths.isInside(dir, src) {
                toast("Can't put \(name) inside itself")
                continue
            }
            let dest = move ? Paths.join(dir, name) : Files.freeName(Paths.join(dir, name))
            do {
                if move {
                    if Paths.exists(dest) {
                        toast("\(name) already exists in \(Paths.basename(dir))")
                        continue
                    }
                    try FileManager.default.moveItem(atPath: src, toPath: dest)
                    followMove(src, dest)
                } else {
                    try Files.copyAll(src, dest)
                }
                last = dest
            } catch {
                toast("\(name): \(error.localizedDescription)")
            }
        }
        fileTree.refresh()
        if let last { fileTree.reveal(last) }
    }

    // MARK: editing

    private func cursorMoved(_ page: EditorPage) {
        guard page === current else { return }
        let (line, col) = page.cursorPosition
        var pos = "Ln \(line + 1), Col \(col + 1)"
        if page.model.hasExtraCarets { pos += " (\(page.model.carets.count) carets)" }
        posLabel.stringValue = pos
        outline.highlight(line: line)
        // throttle, not debounce: send right away, then at most once per interval
        if scrollTimerArmed {
            scrollPending = true
            return
        }
        syncPreviewCursor()
        armScrollTimer()
    }

    private func armScrollTimer() {
        scrollTimerArmed = true
        after(0.04) { [weak self] in
            guard let self else { return }
            self.scrollTimerArmed = false
            if self.scrollPending {
                self.scrollPending = false
                self.syncPreviewCursor()
                self.armScrollTimer()
            }
        }
    }

    private var previewShown: Bool { previewToggle?.state ?? .on == .on }

    func syncPreviewCursor() {
        guard let page = current, page.isTypst, preview.followButton.state == .on, previewShown else { return }
        let bitmap = bitmapPreview
        if bitmap && previewFile == nil { return }
        if !bitmap && (lsp == nil || previewTask == nil) { return }
        // jump only when the caret reaches another line
        let (line, col) = page.cursorPosition
        if let (p, l) = lastJump, p == page.path, l == line { return }
        lastJump = (page.path, line)
        if bitmap {
            preview.pages.syncCursor(path: page.path, line: line, column: col)
            return
        }
        guard let lsp, let task = previewTask else { return }
        // tinymist maps the position against the text it has
        page.flushChanges()
        lsp.command("tinymist.scrollPreview", [JSON(task), ["event": "panelScrollTo", "filepath": JSON(page.path),
                                                            "line": JSON(line), "character": JSON(col)]]) { _ in }
    }

    func formatDocument() {
        guard let page = current, let lsp, page.isTypst else { return }
        page.flushChanges()
        let line = page.cursorPosition.line
        lsp.request("textDocument/formatting", ["textDocument": ["uri": JSON(page.uri)],
                                                "options": ["tabSize": JSON(settings.data.tabWidth), "insertSpaces": true]]) { [weak self] r in
            switch r {
            case let .failure(e): self?.toast("Format failed: \(e.message)")
            case let .success(v):
                let edits = v.arr
                guard !edits.isEmpty else { return }
                let reps = TextEdits.replacements(edits, in: page.text)
                page.model.edit { for (range, text) in reps { page.model.replace(range, text) } }
                page.goto(line: min(line, page.lineIndex.lineCount - 1), column: 0, scroll: false)
            }
        }
    }

    func gotoDefinition() {
        guard let page = current, let lsp, page.isTypst else { return }
        page.flushChanges()
        let pos = page.lspPosition(page.textView.selectedRange().location)
        lsp.request("textDocument/definition", ["textDocument": ["uri": JSON(page.uri)], "position": pos]) { [weak self] r in
            guard let self, case let .success(result) = r else { return }
            let loc = result.array?.first ?? result
            let uri = loc["targetUri"].string ?? loc["uri"].string
            let range = loc["targetSelectionRange"] != .null ? loc["targetSelectionRange"] : loc["range"]
            guard let uri, let path = Paths.path(fromURI: uri), range != .null else {
                self.toast("No definition found")
                return
            }
            self.openLocation(path, line: range["start"]["line"].int ?? 0, character: range["start"]["character"].int ?? 0)
        }
    }

    func showProjectSearch() {
        if settings.data.hiddenSidebarTabs.contains("search") { return }
        setSidebarVisible(true)
        showSidebarTab("search")
        var text: String?
        if let p = current {
            let sel = p.textView.selectedRange()
            if sel.length > 0 {
                let s = p.text.substring(with: sel)
                if !s.contains("\n") { text = s }
            }
        }
        search.focus(with: text)
    }

    func refreshOutline() {
        guard let page = current, page.isTypst, let lsp else {
            outline.setSymbols([])
            return
        }
        page.flushChanges()
        lsp.request("textDocument/documentSymbol", ["textDocument": ["uri": JSON(page.uri)]]) { [weak self] r in
            guard let self, self.current === page else { return }
            self.outline.setSymbols((try? r.get())?.arr ?? [])
            self.outline.highlight(line: page.cursorPosition.line)
        }
    }

    // MARK: sidebar & panels

    func setSidebarVisible(_ on: Bool) {
        sidebarToggle?.state = on ? .on : .off
        guard sidebarHost.isHidden == on else { return }
        sidebarHost.isHidden = !on
        mainSplit.adjustSubviews()
        if on { mainSplit.setPosition(260, ofDividerAt: 0) }
    }

    var sidebarVisible: Bool { !sidebarHost.isHidden }
    var panelVisible: Bool { !bottom.isHidden }

    func showSidebarTab(_ name: String) {
        guard let i = MainWindow.sidebarTabsList.firstIndex(where: { $0.0 == name }) else { return }
        sidebarSelected = name
        sidebarTabs.selectedSegment = i
        let v: NSView
        switch name {
        case "outline": v = outline.view
        case "search": v = search.view
        case "symbols": v = symbols.view
        case "docs": v = docsIndex.view
        default: v = fileTree.view
        }
        for s in sidebarStack.subviews { s.removeFromSuperview() }
        fill(sidebarStack, with: v)
        if name == "docs" { docsIndex.load() }
        if name == "symbols" { symbols.load() }
    }

    /// Show the sidebar tabs that aren't turned off in Preferences.
    private func applySidebarTabs() {
        let hidden = settings.data.hiddenSidebarTabs
        for (i, t) in MainWindow.sidebarTabsList.enumerated() {
            sidebarTabs.setEnabled(!hidden.contains(t.0), forSegment: i)
            sidebarTabs.setWidth(hidden.contains(t.0) ? 0.001 : 32, forSegment: i)
        }
        if hidden.contains(sidebarSelected), let first = MainWindow.sidebarTabsList.first(where: { !hidden.contains($0.0) }) {
            showSidebarTab(first.0)
        }
    }

    func setPanelVisible(_ on: Bool) {
        guard bottom.isHidden == on else { return }
        bottom.isHidden = !on
        rightSplit.adjustSubviews()
        if on { rightSplit.setPosition(max(160, rightSplit.frame.height - 240), ofDividerAt: 0) }
    }

    func selectPanel(_ name: String) {
        guard let i = MainWindow.panelList.firstIndex(where: { $0.0 == name }) else { return }
        panelSelected = name
        panelTabs.selectedSegment = i
        let v: NSView
        switch name {
        case "debug": v = debugPanel.view
        case "log": v = logPanel.view
        case "git": v = git.view
        default: v = problems.view
        }
        for s in panelHost.subviews { s.removeFromSuperview() }
        fill(panelHost, with: v)
        if name == "git" { git.refresh() }
    }

    func showPanel(_ name: String, toggle: Bool) {
        if toggle, panelVisible, panelSelected == name {
            setPanelVisible(false)
            return
        }
        setPanelVisible(true)
        selectPanel(name)
    }

    // MARK: preview

    func setPreviewVisible(_ on: Bool) {
        previewToggle?.state = on ? .on : .off
        if let d = detached {
            if on { d.orderFront(nil) } else { d.orderOut(nil) }
        } else {
            preview.view.isHidden = !on
            topSplit.adjustSubviews()
            if on { topSplit.setPosition(max(360, topSplit.frame.width * 0.52), ofDividerAt: 0) }
        }
        if on {
            updatePreview()
        } else if let lsp {
            // keep the document: shown again, the preview picks up where it was
            stopPreviewTask(lsp)
        }
    }

    func previewTarget() -> String? {
        let cur = current.flatMap { $0.isTypst ? $0.path : nil }
        if let shown = previewFile, let c = cur, previewMembers.contains(c) { return shown }
        return mainFile ?? cur ?? previewFile
    }

    var bitmapPreview: Bool { settings.data.previewRenderer == "bitmap" }

    func updatePreview() {
        guard previewShown else { return }
        if bitmapPreview {
            guard let target = previewTarget() else {
                preview.showMessage("No Preview", "Open a Typst file to see it rendered here.")
                return
            }
            if previewFile != target {
                previewMembers.removeAll()
                preview.pages.clear()
                lastJump = nil
                previewFile = target
            }
            preview.showBitmap(title: Paths.basename(target))
            compileBitmap()
            return
        }
        guard let lsp else { return }
        guard let target = previewTarget() else {
            preview.showMessage("No Preview", "Open a Typst file to see it rendered here.")
            return
        }
        let sameDoc = previewFile == target
        if sameDoc && previewTask != nil { return }
        stopPreviewTask(lsp)
        if !sameDoc { previewMembers.removeAll() }
        previewSeq += 1
        let task = "plars-\(ProcessInfo.processInfo.processIdentifier)-\(previewSeq)"
        previewTask = task
        previewFile = target
        let args: JSON = [[JSON("--task-id"), JSON(task), JSON("--data-plane-host=127.0.0.1:0"),
                           JSON("--invert-colors=\(settings.data.previewInvert)"),
                           JSON("--partial-rendering=\(settings.data.partialRendering)"), JSON(target)]]
        preview.showMessage("Starting Preview…", Paths.basename(target))
        lsp.command("tinymist.doStartPreview", args) { [weak self] r in
            guard let self, self.previewTask == task else { return } // superseded
            switch r {
            case let .success(v) where v["staticServerPort"].int != nil:
                self.preview.showURL(port: v["staticServerPort"].int!, title: Paths.basename(target))
                after(0.8) { [weak self] in
                    self?.lastJump = nil
                    self?.syncPreviewCursor()
                }
            case let .failure(e):
                self.previewTask = nil
                self.preview.showMessage("Preview failed", e.message)
            default:
                self.previewTask = nil
                self.preview.showMessage("Preview failed", "unknown error")
            }
        }
    }

    private func reloadPreview() {
        if bitmapPreview {
            compileBitmap()
        } else if let lsp {
            stopPreviewTask(lsp)
            updatePreview()
        }
    }

    /// Compile for the built-in preview, with the unsaved buffers.
    func compileBitmap() {
        guard let main = previewFile else { return }
        let root: String
        if let r = projectRoot, Paths.isInside(main, r) { root = r } else { root = Paths.parent(main) }
        var overlay: [String: String] = [:]
        for p in pages where p.isModified { overlay[p.path] = p.string }
        preview.pages.compile(root: root, main: main, overlay: overlay)
    }

    /// Recompile shortly, coalescing bursts of keystrokes.
    private func scheduleBitmapCompile() {
        guard bitmapPreview, previewShown, !bitmapTimerArmed else { return }
        bitmapTimerArmed = true
        after(0.03) { [weak self] in
            self?.bitmapTimerArmed = false
            self?.compileBitmap()
        }
    }

    private func applyPreviewInvert() {
        let invert: Bool
        switch settings.data.previewInvert {
        case "always": invert = true
        case "auto": invert = NSApp.isDark
        default: invert = false
        }
        preview.pages.setInverted(invert)
    }

    @objc private func appearanceChanged() {
        DispatchQueue.main.async {
            for p in self.pages { p.applySettings() }
            self.applyPreviewInvert()
        }
    }

    private func stopPreviewTask(_ lsp: LSPClient) {
        if let task = previewTask {
            lsp.command("tinymist.doKillPreview", [JSON(task)]) { _ in }
            previewTask = nil
        }
    }

    private func killPreview(with lsp: LSPClient) {
        stopPreviewTask(lsp)
        previewFile = nil
        previewMembers.removeAll()
    }

    func setMainFile(_ path: String?, fromButton: Bool) {
        mainFile = path
        if !fromButton, (preview.lockButton.state == .on) != (path != nil) {
            preview.lockButton.state = path != nil ? .on : .off
            preview.lockChanged()
        }
        if let lsp { lsp.command("tinymist.pinMain", [path.map { JSON($0) } ?? .null]) { _ in } }
        if let path { toast("Main file: \(Paths.basename(path))") }
        fileTree.mainFile = path
        updatePreview()
    }

    private func toggleDetach() {
        DispatchQueue.main.async {
            if self.detached != nil { self.reattachPreview() } else { self.detachPreview() }
        }
    }

    private func detachPreview() {
        preview.view.removeFromSuperview()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1000), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Preview — Plars"
        w.isReleasedWhenClosed = false
        let host = NSView()
        w.contentView = host
        fill(host, with: preview.view)
        preview.view.isHidden = false
        preview.setDetached(true)
        NotificationCenter.default.addObserver(self, selector: #selector(detachedClosing(_:)), name: NSWindow.willCloseNotification, object: w)
        detached = w
        w.center()
        w.makeKeyAndOrderFront(nil)
        topSplit.adjustSubviews()
    }

    @objc private func detachedClosing(_ n: Notification) {
        DispatchQueue.main.async { self.reattachPreview() }
    }

    private func reattachPreview() {
        guard let w = detached else { return }
        detached = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: w)
        preview.view.removeFromSuperview()
        topSplit.addArrangedSubview(preview.view)
        topSplit.setHoldingPriority(.init(260), forSubviewAt: 1)
        preview.view.isHidden = !previewShown
        preview.setDetached(false)
        w.orderOut(nil)
        DispatchQueue.main.async {
            self.topSplit.adjustSubviews()
            self.topSplit.setPosition(max(360, self.topSplit.frame.width * 0.52), ofDividerAt: 0)
        }
    }

    var previewDetached: Bool { detached != nil }

    // MARK: export

    func debugTarget() -> String? {
        mainFile ?? current.flatMap { $0.isTypst ? $0.path : nil } ?? previewFile
    }

    func export(_ kind: String, failed: ((String) -> Void)? = nil, then: ((String) -> Void)? = nil) {
        guard let target = debugTarget(), let lsp else {
            let msg = lsp == nil ? "Export needs tinymist" : "Nothing to export — open a Typst file"
            toast(msg)
            failed?(msg)
            return
        }
        for p in pages { p.flushChanges() }
        let opts: JSON = kind == "png" || kind == "svg" ? ["page": ["merged": ["gap": "12pt"]]] : [:]
        let (cmd, ext): (String, String)
        switch kind {
        case "png": (cmd, ext) = ("tinymist.exportPng", "png")
        case "svg": (cmd, ext) = ("tinymist.exportSvg", "svg")
        case "html": (cmd, ext) = ("tinymist.exportHtml", "html")
        case "markdown": (cmd, ext) = ("tinymist.exportMarkdown", "md")
        default: (cmd, ext) = ("tinymist.exportPdf", "pdf")
        }
        lsp.command(cmd, [JSON(target), opts]) { [weak self] r in
            guard let self else { return }
            switch r {
            case let .failure(e):
                let msg = e.message
                var short = msg.components(separatedBy: "document is not available for export:").last ?? msg
                short = short.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                short = short.components(separatedBy: "\\n").first ?? ""
                self.toast("Export failed — \(short.isEmpty ? "see Problems" : short)")
                failed?(msg)
            case let .success(v):
                let out = Project.findOutput(v) ?? ((target as NSString).deletingPathExtension + "." + ext)
                if let then {
                    then(out)
                    return
                }
                self.lastExport = out
                self.toasts.show("Exported \(Paths.basename(out))", button: "Open", timeout: 6) {
                    openExternally(URL(fileURLWithPath: out))
                }
            }
        }
    }

    private(set) var lastExport: String?

    func exportPDFAs() {
        guard let target = debugTarget(), let window else {
            toast("Nothing to export — open a Typst file")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export PDF As"
        panel.nameFieldStringValue = ((Paths.basename(target) as NSString).deletingPathExtension) + ".pdf"
        panel.allowedContentTypes = [.pdf]
        panel.beginSheetModal(for: window) { [weak self] r in
            guard let self, r == .OK, let dest = panel.url?.path else { return }
            self.export("pdf", then: { [weak self] out in
                do {
                    if out != dest {
                        if Paths.exists(dest) { try FileManager.default.removeItem(atPath: dest) }
                        try FileManager.default.copyItem(atPath: out, toPath: dest)
                    }
                    self?.toast("Exported \(Paths.basename(dest))")
                } catch {
                    self?.toast(error.localizedDescription)
                }
            })
        }
    }

    // MARK: debugging

    func allBreakpoints() -> [String: [Int]] {
        var out = breakpoints.mapValues { Array($0).sorted() }
        for p in pages { out[p.path] = Array(p.breakpoints).sorted() }
        return out
    }

    func showExecLocation(_ path: String, line: Int, column: Int) {
        clearExecLocation()
        if let p = openFile(path) {
            p.setExecLine(line)
            p.goto(line: line, column: column, scroll: false)
        }
    }

    func clearExecLocation() {
        for p in pages { p.setExecLine(nil) }
    }

    func debugStateChanged(active: Bool, stopped: Bool) {
        debugButton?.isEnabled = !active || stopped
        debugButton?.toolTip = active ? "Continue (F5)" : "Debug current document (F5)"
        debugButton?.contentTintColor = active ? .controlAccentColor : nil
    }

    // MARK: misc

    func showDocs(_ url: String) {
        DocsWindow.show(url)
    }

    func showUniverse(_ shelf: UniverseShelf) {
        let u = universe ?? UniverseWindow(owner: self)
        universe = u
        u.open(shelf: shelf)
        u.showWindow(nil)
        u.window?.makeKeyAndOrderFront(nil)
    }

    func universeClosed() { universe = nil }

    func toast(_ text: String) {
        toasts.show(text)
    }

    func refreshRecent() {
        for v in recentStack.arrangedSubviews { v.removeFromSuperview() }
        let recents = settings.data.recentProjects.filter { Paths.isDirectory($0) }
        if recents.isEmpty {
            recentStack.addArrangedSubview(dimLabel("No recent projects", size: NSFont.systemFontSize))
        }
        for path in recents {
            let open = NSButton(title: "", target: nil, action: nil)
            open.bezelStyle = .inline
            open.isBordered = false
            open.alignment = .left
            let title = NSMutableAttributedString(string: Paths.basename(path), attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                                                          .foregroundColor: NSColor.linkColor])
            title.append(NSAttributedString(string: "   " + Paths.tilde(path), attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                                                       .foregroundColor: NSColor.secondaryLabelColor]))
            open.attributedTitle = title
            open.toolTip = path
            open.onAction { [weak self] in self?.openFolder(path, openMain: true) }
            let rm = iconButton("trash", "Remove from recents") { [weak self] in
                self?.settings.removeRecent(path)
                self?.refreshRecent()
            }
            recentStack.addArrangedSubview(hstack([open, spacer(), rm]))
        }
    }

    func updateTitle() {
        let project = projectRoot.map(Paths.basename) ?? "Plars"
        if let p = current {
            window?.title = "\(p.isModified ? "• " : "")\(p.title) — \(project)"
            window?.subtitle = Paths.relative(p.path, to: projectRoot)
        } else {
            window?.title = project
            window?.subtitle = projectRoot.map(Paths.tilde) ?? ""
        }
        if let p = current { window?.representedURL = URL(fileURLWithPath: p.path) } else { window?.representedURL = nil }
        window?.isDocumentEdited = hasUnsaved
    }

    private func settingChanged(_ key: String) {
        switch key {
        case "hidden_sidebar_tabs": applySidebarTabs()
        case "git_enabled": applyGitSetting()
        case "tinymist_path": startLSP(root: projectRoot ?? Paths.home)
        case "preview_renderer":
            if let lsp { stopPreviewTask(lsp) }
            // same document, other renderer; drop pages of an earlier one
            preview.pages.clear()
            lastJump = nil
            updatePreview()
            syncPreviewCursor()
        case "preview_invert", "partial_rendering":
            applyPreviewInvert()
            if let lsp { stopPreviewTask(lsp) }
            updatePreview()
        case "keymap":
            (NSApp.delegate as? AppDelegate)?.applyAccels()
        case "follow_cursor":
            let f = settings.data.followCursor
            preview.followButton.state = f ? .on : .off
        case "recent_projects": refreshRecent()
        default: break
        }
    }

    // MARK: NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        splitView === mainSplit ? 180 : proposedMinimumPosition
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        splitView === mainSplit ? 420 : proposedMaximumPosition
    }
}
