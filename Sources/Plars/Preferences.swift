import AppKit
import WebKit
import PlarsKit

// Preferences, the keyboard shortcuts window and the Typst documentation window.

/// A switch row that writes one Boolean setting.
private func switchRow(_ title: String, subtitle: String = "", on: Bool, _ f: @escaping (Bool) -> Void) -> (NSView, NSSwitch) {
    let s = NSSwitch()
    s.state = on ? .on : .off
    s.onAction { [weak s] in f(s?.state == .on) }
    s.setAccessibilityLabel(title)
    return (prefRow(title, subtitle: subtitle.isEmpty ? nil : subtitle, suffix: [s]), s)
}

/// A number row with a stepper.
private func spinRow(_ title: String, value: Int, range: ClosedRange<Int>, _ f: @escaping (Int) -> Void) -> NSView {
    let field = NSTextField(string: "\(value)")
    field.alignment = .right
    field.widthAnchor.constraint(equalToConstant: 44).isActive = true
    let stepper = NSStepper()
    stepper.minValue = Double(range.lowerBound)
    stepper.maxValue = Double(range.upperBound)
    stepper.increment = 1
    stepper.integerValue = value
    stepper.valueWraps = false
    stepper.onAction { [weak field, weak stepper] in
        guard let stepper else { return }
        field?.integerValue = stepper.integerValue
        f(stepper.integerValue)
    }
    field.onAction { [weak field, weak stepper] in
        guard let field else { return }
        let v = min(max(field.integerValue, range.lowerBound), range.upperBound)
        field.integerValue = v
        stepper?.integerValue = v
        f(v)
    }
    field.setAccessibilityLabel(title)
    return prefRow(title, suffix: [field, stepper])
}

/// A pop-up row.
private func comboRow(_ title: String, subtitle: String = "", items: [String], selected: Int, _ f: @escaping (Int) -> Void) -> NSView {
    let p = NSPopUpButton()
    p.addItems(withTitles: items)
    p.selectItem(at: max(0, selected))
    p.onAction { [weak p] in f(p?.indexOfSelectedItem ?? 0) }
    p.setAccessibilityLabel(title)
    return prefRow(title, subtitle: subtitle.isEmpty ? nil : subtitle, suffix: [p])
}

private func page(_ groups: [NSView]) -> NSView {
    let stack = vstack(groups, spacing: 24)
    stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
    for g in groups { g.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true }
    return scrollPage(stack)
}

final class PreferencesWindow: NSWindowController, NSWindowDelegate {
    private static var shared: PreferencesWindow?
    private let settings = Settings.shared
    private var tabs: NSTabViewController!

    static func show() {
        let p = shared ?? PreferencesWindow()
        shared = p
        p.showWindow(nil)
        p.window?.makeKeyAndOrderFront(nil)
    }

    static var current: PreferencesWindow? { shared }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 640), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Preferences"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 520, height: 400)
        super.init(window: w)
        w.delegate = self
        build()
        w.setContentSize(NSSize(width: 620, height: 640))
        w.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { PreferencesWindow.shared = nil }

    private func build() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for (title, icon, view) in [("Editor", "square.and.pencil", editorPage()), ("Typst", "function", typstPage())] {
            let vc = NSViewController()
            vc.view = view
            vc.view.frame = NSRect(x: 0, y: 0, width: 620, height: 600)
            vc.title = title
            let item = NSTabViewItem(viewController: vc)
            item.label = title
            item.image = symbol(icon, title)
            tabs.addTabViewItem(item)
        }
        self.tabs = tabs
        window?.contentViewController = tabs
    }

    func select(tab: String) {
        if let i = tabs.tabViewItems.firstIndex(where: { $0.label == tab }) { tabs.selectedTabViewItemIndex = i }
    }

    private func editorPage() -> NSView {
        let s = settings.data
        // appearance
        let themes = EditorTheme.all
        let ids = ["auto"] + themes.map(\.id)
        let names = ["Follow system (Adwaita)"] + themes.map(\.name)
        let scheme = comboRow("Color scheme", items: names, selected: ids.firstIndex(of: s.styleScheme) ?? 0) { [weak self] i in
            self?.settings.set("style_scheme") { $0.styleScheme = ids[i] }
        }
        var families = ["Monospace"]
        let fixed = Set((NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []).compactMap { NSFont(name: $0, size: 12)?.familyName })
        families += fixed.sorted()
        if !families.contains(s.fontFamily) { families.append(s.fontFamily) }
        let others = NSFontManager.shared.availableFontFamilies.filter { !fixed.contains($0) }
        let fontNames = families + ["—"] + others
        let font = comboRow("Font", items: fontNames, selected: fontNames.firstIndex(of: s.fontFamily) ?? 0) { [weak self] i in
            let f = fontNames[i]
            if f != "—" { self?.settings.set("font_family") { $0.fontFamily = f } }
        }
        let size = spinRow("Font size", value: s.fontSize, range: 6...48) { [weak self] v in self?.settings.set("font_size") { $0.fontSize = v } }
        let appearance = prefGroup("Appearance", rows: [scheme, font, size])

        // behaviour
        let keymaps = Keymaps.all
        let km = comboRow("Keymap", subtitle: "Key bindings modelled on another editor", items: keymaps.map(\.name),
                          selected: keymaps.firstIndex { $0.id == s.keymap } ?? 0) { [weak self] i in
            self?.settings.set("keymap") { $0.keymap = keymaps[i].id }
        }
        let switches: [(String, String, String, Bool, (inout SettingsData, Bool) -> Void)] = [
            ("show_line_numbers", "Line numbers", "", s.showLineNumbers, { $0.showLineNumbers = $1 }),
            ("show_minimap", "Minimap", "A small view of the whole file beside it", s.showMinimap, { $0.showMinimap = $1 }),
            ("highlight_current_line", "Highlight current line", "", s.highlightCurrentLine, { $0.highlightCurrentLine = $1 }),
            ("wrap_text", "Wrap lines", "", s.wrapText, { $0.wrapText = $1 }),
            ("auto_save", "Auto-save", "Save two seconds after you stop typing", s.autoSave, { $0.autoSave = $1 }),
        ]
        var behaviour: [NSView] = [km]
        for (key, title, subtitle, on, put) in switches {
            behaviour.append(switchRow(title, subtitle: subtitle, on: on) { [weak self] v in self?.settings.set(key) { put(&$0, v) } }.0)
        }
        behaviour.append(spinRow("Indent width", value: s.tabWidth, range: 1...8) { [weak self] v in self?.settings.set("tab_width") { $0.tabWidth = v } })
        let behaviourGroup = prefGroup("Behaviour", rows: behaviour)

        // sidebar tabs: the last one stays on, as an empty sidebar would just be a blank pane
        var tabSwitches: [NSSwitch] = []
        var tabRows: [NSView] = []
        let lockLast = { (switches: [NSSwitch]) in
            let on = switches.filter { $0.state == .on }.count
            for sw in switches { sw.isEnabled = !(on == 1 && sw.state == .on) }
        }
        for (name, title, icon) in MainWindow.sidebarTabsList {
            let (row, sw) = switchRow(title, on: !s.hiddenSidebarTabs.contains(name)) { _ in }
            if let stack = row as? NSStackView, let img = symbol(icon, title) {
                stack.insertArrangedSubview(NSImageView(image: img), at: 0)
            }
            tabSwitches.append(sw)
            tabRows.append(row)
        }
        for sw in tabSwitches {
            sw.onAction { [weak self] in
                let hidden = zip(MainWindow.sidebarTabsList, tabSwitches).filter { $0.1.state != .on }.map { $0.0.0 }
                self?.settings.set("hidden_sidebar_tabs") { $0.hiddenSidebarTabs = hidden }
                lockLast(tabSwitches)
            }
        }
        lockLast(tabSwitches)
        let tabsGroup = prefGroup("Sidebar Tabs", rows: tabRows)

        let git = switchRow("Git", subtitle: "The Git panel, change colours in the file tree and change bars beside the line numbers", on: s.gitEnabled) { [weak self] v in
            self?.settings.set("git_enabled") { $0.gitEnabled = v }
        }.0
        let vc = prefGroup("Version Control", rows: [git])
        return page([appearance, behaviourGroup, tabsGroup, vc])
    }

    private func typstPage() -> NSView {
        let s = settings.data
        let path = NSTextField(string: s.tinymistPath)
        path.placeholderString = Env.which("tinymist") ?? "search $PATH"
        path.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        let apply = button("Apply") { [weak self, weak path] in
            let t = path?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
            self?.settings.set("tinymist_path") { $0.tinymistPath = t }
        }
        path.onAction { [weak apply] in apply?.performClick(nil) }
        let choose = button("Choose…") { [weak self, weak path] in
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.treatsFilePackagesAsDirectories = true
            panel.message = "Choose the tinymist executable"
            guard let w = self?.window else { return }
            panel.beginSheetModal(for: w) { r in
                guard r == .OK, let p = panel.url?.path else { return }
                path?.stringValue = p
                self?.settings.set("tinymist_path") { $0.tinymistPath = p }
            }
        }
        let pathRow = prefRow("tinymist executable", subtitle: "Empty searches $PATH and Homebrew’s folders", suffix: [path, choose, apply])
        let server = prefGroup("tinymist", description: "Language server, live preview, export and debug adapter", rows: [pathRow])

        var partialSwitch: NSSwitch?
        let builtin = switchRow("Built-in renderer", subtitle: "Compile inside Plars and show the pages as images, instead of tinymist’s web preview. Works without tinymist.",
                                on: s.previewRenderer == "bitmap") { [weak self] on in
            self?.settings.set("preview_renderer") { $0.previewRenderer = on ? "bitmap" : "tinymist" }
            partialSwitch?.isEnabled = !on
        }.0
        let modes = ["never", "auto", "always"]
        let inv = comboRow("Invert preview colours", subtitle: "“Auto” follows the dark appearance", items: ["Never", "Auto", "Always"],
                           selected: modes.firstIndex(of: s.previewInvert) ?? 0) { [weak self] i in
            self?.settings.set("preview_invert") { $0.previewInvert = modes[i] }
        }
        let follow = switchRow("Follow cursor in preview", on: s.followCursor) { [weak self] v in self?.settings.set("follow_cursor") { $0.followCursor = v } }.0
        let (partial, psw) = switchRow("Partial rendering", subtitle: "Only render the visible pages; smoother scrolling in long documents (tinymist preview)",
                                       on: s.partialRendering) { [weak self] v in self?.settings.set("partial_rendering") { $0.partialRendering = v } }
        psw.isEnabled = s.previewRenderer != "bitmap"
        partialSwitch = psw
        let prev = prefGroup("Preview", rows: [builtin, inv, follow, partial])
        return page([server, prev])
    }
}

// MARK: - keyboard shortcuts

final class ShortcutsWindow: NSWindowController, NSWindowDelegate {
    private static var shared: ShortcutsWindow?

    static func show() {
        shared?.close()
        let s = ShortcutsWindow()
        shared = s
        s.showWindow(nil)
    }

    static var current: ShortcutsWindow? { shared }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 680), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Keyboard Shortcuts"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        let km = Keymaps.get(Settings.shared.data.keymap)
        let row = { (keys: String, what: String) -> NSView in
            let k = label(keys, size: 12, color: .secondaryLabelColor)
            k.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            k.setContentCompressionResistancePriority(.required, for: .horizontal)
            return prefRow(what, suffix: [k])
        }
        var editor: [NSView] = [
            row(km.addCursorClick.symbols + "Click", "Add / remove caret"),
            row("⎋", "Remove extra carets"),
            row("⌃Space", "Completion"),
        ]
        var app: [NSView] = []
        for (keys, cmd) in km.displayBindings {
            let what = Keymaps.describe(cmd)
            if cmd.hasPrefix("win.") || cmd.hasPrefix("app.") {
                if keys.contains(" ") { app.append(row(keys, what)) }
            } else {
                editor.append(row(keys, what))
            }
        }
        for (action, accels) in km.accels where !accels.isEmpty {
            app.append(row(accels.map(\.label).joined(separator: " / "), Keymaps.describe(action)))
        }
        let groups = [
            prefGroup("Editor", description: "\(km.name) keymap — change it in Preferences", rows: editor),
            prefGroup("Application", rows: app),
        ]
        w.contentView = page(groups)
        w.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { ShortcutsWindow.shared = nil }
}

// MARK: - Typst documentation

final class DocsWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    private static var shared: DocsWindow?
    let web = WKWebView()
    private var back: NSButton!
    private var forward: NSButton!

    /// The docs window, opened at `url`.
    static func show(_ url: String) {
        let d = shared ?? DocsWindow()
        shared = d
        d.load(url)
        d.showWindow(nil)
        d.window?.makeKeyAndOrderFront(nil)
    }

    static var current: DocsWindow? { shared }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Typst Documentation"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        web.navigationDelegate = self
        back = iconButton("chevron.left", "Back") { [weak self] in self?.web.goBack() }
        forward = iconButton("chevron.right", "Forward") { [weak self] in self?.web.goForward() }
        let home = iconButton("house", "Overview") { [weak self] in self?.load(Plars.docsURL) }
        let open = iconButton("safari", "Open in the web browser") { [weak self] in if let u = self?.web.url { openLink(u) } }
        let bar = hstack([back, forward, home, spacer(), open], spacing: 4)
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        let content = NSView()
        let sep = separator()
        for v in [bar, sep, web] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.topAnchor.constraint(equalTo: sep.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        w.contentView = content
        w.center()
        updateButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { DocsWindow.shared = nil }

    func load(_ url: String) {
        if let u = URL(string: url) { web.load(URLRequest(url: u)) }
    }

    private func updateButtons() {
        back.isEnabled = web.canGoBack
        forward.isEnabled = web.canGoForward
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateButtons()
        if let t = webView.title, !t.isEmpty { window?.title = t }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { updateButtons() }

    // the docs stay here; other sites open in the browser
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // typst.app or a subdomain: hasSuffix("typst.app") also let eviltypst.app in
        if navigationAction.navigationType == .linkActivated, let u = navigationAction.request.url,
           !Links.isOnDomain(u, "typst.app") {
            decisionHandler(.cancel)
            openLink(u)
            return
        }
        decisionHandler(.allow)
    }
}
