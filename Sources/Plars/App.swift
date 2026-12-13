import AppKit
import PlarsKit
import PlarsCore

// The application: windows, the main menu (with the keymap's shortcuts),
// opening files and folders from Finder or the command line, quitting.

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private(set) var windows: [MainWindow] = []
    private let settings = Settings.shared
    private var launched = false
    private var pendingOpen: [String] = []
    private var openedAtLaunch = Set<String>()
    private var smoke: SmokeTest?
    private var smokeMode = false
    private let recentMenu = NSMenu(title: "Open Recent")
    private var settingsListener = 0

    // MARK: launching

    func applicationWillFinishLaunching(_ notification: Notification) {
        smokeMode = CommandLine.arguments.contains("--smoke-test")
        buildMenu()
        applyAccels()
        settingsListener = settings.connect { [weak self] key in
            if key == "keymap" { self?.applyAccels() }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--smoke-test"), i + 1 < args.count {
            launched = true
            let s = SmokeTest(project: absolute(args[i + 1]), app: self)
            smoke = s
            NSApp.activate(ignoringOtherApps: true)
            s.start()
            return
        }
        var paths: [String] = []
        var skip = false
        for a in args {
            if skip { skip = false; continue }
            if a.hasPrefix("-NS") || a.hasPrefix("-Apple") { skip = true; continue } // `-NSKey value` defaults
            if a.hasPrefix("-") { continue } // -psn_…
            paths.append(absolute(a))
        }
        launched = true
        var all: [String] = []
        for p in pendingOpen + paths where !all.contains(p) { all.append(p) }
        pendingOpen = []
        openedAtLaunch = Set(all)
        if all.isEmpty { newWindow().showWindow(nil) } else { open(all) }
        NSApp.activate(ignoringOtherApps: true)
        // a later open of the same paths (AppKit replays argv as documents) is a repeat
        after(2) { [weak self] in self?.openedAtLaunch = [] }
    }

    private func absolute(_ p: String) -> String {
        let e = (p as NSString).expandingTildeInPath
        if e.hasPrefix("/") { return (e as NSString).standardizingPath }
        return (Paths.join(FileManager.default.currentDirectoryPath, e) as NSString).standardizingPath
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !smokeMode else { return }
        let paths = urls.filter(\.isFileURL).map(\.path).filter { !openedAtLaunch.contains($0) }
        if !launched {
            pendingOpen += paths
            return
        }
        open(paths)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag && !smokeMode { newWindow().showWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: windows

    @discardableResult
    func newWindow() -> MainWindow {
        let w = MainWindow()
        if let last = windows.last?.window, let win = w.window {
            win.setFrameTopLeftPoint(win.cascadeTopLeft(from: NSPoint(x: last.frame.minX, y: last.frame.maxY)))
        } else {
            w.window?.center()
        }
        windows.append(w)
        return w
    }

    /// Open folders as projects and files in the window of the project they're in.
    func open(_ paths: [String]) {
        for path in paths {
            if Paths.isDirectory(path) {
                openWindow(folder: path)
                continue
            }
            if !Paths.exists(path) { FileManager.default.createFile(atPath: path, contents: Data()) }
            if let w = windows.first(where: { $0.findPage(path) != nil || ($0.projectRoot.map { Paths.isInside(path, $0) } ?? false) }) {
                _ = w.openFile(path)
                w.showWindow(nil)
                continue
            }
            let w = emptyWindow() ?? newWindow()
            w.openFolder(Paths.parent(path), openMain: false)
            _ = w.openFile(path)
            w.showWindow(nil)
        }
    }

    /// A window showing nothing yet, to fill instead of opening another.
    private func emptyWindow() -> MainWindow? {
        windows.first { $0.projectRoot == nil && $0.pages.isEmpty }
    }

    /// A window for project `folder` (one already showing it comes forward).
    func openWindow(folder: String) {
        if let w = windows.first(where: { $0.projectRoot == folder }) {
            w.showWindow(nil)
            return
        }
        let w = emptyWindow() ?? newWindow()
        w.openFolder(folder, openMain: true)
        w.showWindow(nil)
    }

    func windowClosed(_ w: MainWindow) {
        windows.removeAll { $0 === w }
    }

    private var frontWindow: MainWindow? {
        (NSApp.keyWindow?.windowController as? MainWindow) ?? (NSApp.mainWindow?.windowController as? MainWindow) ?? windows.last
    }

    // MARK: quitting

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let dirty = windows.filter(\.hasUnsaved)
        if dirty.isEmpty || smokeMode { return .terminateNow }
        func next(_ rest: [MainWindow]) {
            guard let w = rest.first else {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            w.window?.makeKeyAndOrderFront(nil)
            w.confirmUnsaved(w.unsavedPages) { ok in
                if ok { next(Array(rest.dropFirst())) } else { NSApp.reply(toApplicationShouldTerminate: false) }
            }
        }
        next(dirty)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        for w in windows { w.shutdown(quitting: true) }
        settings.save()
    }

    // MARK: actions

    func run(_ action: String) {
        switch action {
        case "app.preferences": PreferencesWindow.show()
        case "app.quit": NSApp.terminate(nil)
        case "app.new-window": newWindow().showWindow(nil)
        case "app.about": showAbout()
        default:
            frontWindow?.run(action)
        }
    }

    @objc func showPreferences(_ sender: Any?) { PreferencesWindow.show() }

    @objc func appAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, let a = item.representedObject as? String { run(a) }
    }

    private func showAbout() {
        let credits = NSMutableAttributedString(
            string: "A Typst editor with a built-in live preview, and diagnostics, export and a debugger from tinymist.\n\nTypst \(TypstCore.typstVersion)\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        credits.append(NSAttributedString(string: Plars.website, attributes: [.font: NSFont.systemFont(ofSize: 11), .link: Plars.website]))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Plars",
            .applicationVersion: Plars.version,
            .version: "",
            .credits: credits,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: the main menu

    /// A menu item for a Plars action: `app.*` here, the rest through the key window.
    private func item(_ title: String, _ action: String) -> NSMenuItem {
        let mi: NSMenuItem
        if action.hasPrefix("app.") {
            mi = NSMenuItem(title: title, action: #selector(appAction(_:)), keyEquivalent: "")
            mi.target = self
        } else {
            mi = NSMenuItem(title: title, action: #selector(MainWindow.performAction(_:)), keyEquivalent: "")
        }
        mi.representedObject = action
        return mi
    }

    private func std(_ title: String, _ sel: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: Selector(sel), keyEquivalent: key)
        mi.keyEquivalentModifierMask = mods
        return mi
    }

    private func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let m = NSMenu(title: title)
        for i in items { m.addItem(i) }
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        top.submenu = m
        return top
    }

    private func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem { menu(title, items) }

    private func buildMenu() {
        let main = NSMenu()
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        main.addItem(menu("Plars", [
            item("About Plars", "app.about"),
            .separator(),
            item("Preferences…", "app.preferences"),
            item("Keyboard Shortcuts", "win.shortcuts"),
            .separator(),
            servicesItem,
            .separator(),
            std("Hide Plars", "hide:", "h"),
            std("Hide Others", "hideOtherApplications:", "h", [.command, .option]),
            std("Show All", "unhideAllApplications:"),
            .separator(),
            item("Quit Plars", "app.quit"),
        ]))
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.submenu = recentMenu
        recentMenu.delegate = self
        main.addItem(menu("File", [
            item("New File…", "win.new-file"),
            item("New Project from Template…", "win.new-project"),
            item("New Window", "app.new-window"),
            .separator(),
            item("Open File…", "win.open-file"),
            item("Open Folder…", "win.open-folder"),
            recent,
            .separator(),
            item("Close Tab", "win.close-tab"),
            std("Close Window", "performClose:", "w", [.command, .shift]),
            item("Save", "win.save"),
            item("Save All", "win.save-all"),
            item("Reload from Disk", "win.reload"),
            .separator(),
            sub("Export", [
                item("Export PDF", "win.export::pdf"),
                item("Export PDF As…", "win.export-as"),
                item("Export PNG", "win.export::png"),
                item("Export SVG", "win.export::svg"),
                item("Export HTML", "win.export::html"),
                item("Export Markdown", "win.export::markdown"),
            ]),
        ]))
        main.addItem(menu("Edit", [
            std("Undo", "undo:", "z"),
            std("Redo", "redo:", "z", [.command, .shift]),
            .separator(),
            std("Cut", "cut:", "x"),
            std("Copy", "copy:", "c"),
            std("Paste", "paste:", "v"),
            std("Select All", "selectAll:", "a"),
            .separator(),
            item("Find…", "win.find"),
            item("Replace…", "win.replace"),
            item("Find in Project", "win.find-project"),
            .separator(),
            item("Format Document", "win.format"),
            item("Toggle Line Comment", "comment.line"),
            item("Toggle Block Comment", "comment.block"),
            item("Duplicate Line", "line.duplicate"),
            item("Delete Line", "line.delete"),
            item("Move Line Up", "line.move-up"),
            item("Move Line Down", "line.move-down"),
            .separator(),
            sub("Selection", [
                item("Add Next Match", "cursor.add-next-match"),
                item("Select All Matches", "cursor.select-all-matches"),
                item("Add Caret Above", "cursor.add-above"),
                item("Add Caret Below", "cursor.add-below"),
                item("Select Line", "line.select"),
                item("Expand Selection", "select.expand"),
                item("Shrink Selection", "select.shrink"),
            ]),
            .separator(),
            item("Go to Line…", "win.goto-line"),
            item("Go to Definition", "win.goto-definition"),
            item("Go to Matching Bracket", "goto.bracket"),
        ]))
        main.addItem(menu("View", [
            item("Toggle Sidebar", "win.toggle-sidebar"),
            item("Toggle Bottom Panel", "win.toggle-panel"),
            item("Toggle Preview", "win.toggle-preview"),
            .separator(),
            item("Problems", "win.problems"),
            item("Log", "win.log"),
            item("Git", "win.git"),
            .separator(),
            item("Zoom In", "win.zoom-in"),
            item("Zoom Out", "win.zoom-out"),
            .separator(),
            item("Next Tab", "win.next-tab"),
            item("Previous Tab", "win.prev-tab"),
            .separator(),
            std("Enter Full Screen", "toggleFullScreen:", "f", [.command, .control]),
        ]))
        main.addItem(menu("Debug", [
            item("Start / Continue", "win.debug-continue"),
            item("Stop", "win.debug-stop"),
            .separator(),
            item("Step Over", "win.debug-next"),
            item("Step Into", "win.debug-in"),
            item("Step Out", "win.debug-out"),
            .separator(),
            item("Toggle Breakpoint", "win.toggle-breakpoint"),
            item("Show Debugger", "win.debug"),
        ]))
        main.addItem(menu("Tools", [
            item("Typst Universe", "win.universe"),
            item("Typst Documentation", "win.docs"),
            .separator(),
            item("Restart Language Server", "win.restart-lsp"),
        ]))
        let window = menu("Window", [
            std("Minimize", "performMiniaturize:", "m"),
            std("Zoom", "performZoom:"),
            .separator(),
            std("Bring All to Front", "arrangeInFront:"),
        ])
        NSApp.windowsMenu = window.submenu
        main.addItem(window)
        let help = menu("Help", [
            item("Typst Documentation", "win.docs"),
            item("Keyboard Shortcuts", "win.shortcuts"),
            NSMenuItem("Plars Website") { if let u = URL(string: Plars.website) { openExternally(u) } },
        ])
        NSApp.helpMenu = help.submenu
        main.addItem(help)
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        for p in settings.data.recentProjects {
            let mi = NSMenuItem(Paths.tilde(p)) { [weak self] in self?.openWindow(folder: p) }
            mi.image = NSWorkspace.shared.icon(forFile: p)
            mi.image?.size = NSSize(width: 16, height: 16)
            menu.addItem(mi)
        }
        if !settings.data.recentProjects.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem("Clear Menu") { [weak self] in
            self?.settings.set("recent_projects") { $0.recentProjects = [] }
        }
        clear.isEnabled = !settings.data.recentProjects.isEmpty
        menu.addItem(clear)
    }

    /// Put the keymap's shortcuts on the menu items.
    func applyAccels() {
        let km = Keymaps.get(settings.data.keymap)
        func walk(_ m: NSMenu) {
            for mi in m.items {
                if let sm = mi.submenu { walk(sm) }
                guard let action = mi.representedObject as? String else { continue }
                var chords = km.accel(for: action)
                if chords.isEmpty, !action.hasPrefix("win."), !action.hasPrefix("app."), let seq = km.keys(for: action), seq.count == 1 {
                    chords = seq
                }
                if let c = chords.first, let (key, mods) = AppDelegate.keyEquivalent(c) {
                    mi.keyEquivalent = key
                    mi.keyEquivalentModifierMask = mods
                } else {
                    mi.keyEquivalent = ""
                    mi.keyEquivalentModifierMask = []
                }
            }
        }
        if let m = NSApp.mainMenu { walk(m) }
    }

    /// A chord as a menu key equivalent.
    static func keyEquivalent(_ c: Chord) -> (String, NSEvent.ModifierFlags)? {
        var mods: NSEvent.ModifierFlags = []
        if c.mods.contains(.command) { mods.insert(.command) }
        if c.mods.contains(.control) { mods.insert(.control) }
        if c.mods.contains(.option) { mods.insert(.option) }
        if c.mods.contains(.shift) { mods.insert(.shift) }
        let fn = { (code: Int) in String(Character(UnicodeScalar(UInt32(code))!)) }
        let special: [String: String] = [
            "up": fn(NSUpArrowFunctionKey), "down": fn(NSDownArrowFunctionKey), "left": fn(NSLeftArrowFunctionKey),
            "right": fn(NSRightArrowFunctionKey), "page_up": fn(NSPageUpFunctionKey), "page_down": fn(NSPageDownFunctionKey),
            "home": fn(NSHomeFunctionKey), "end": fn(NSEndFunctionKey), "delete": fn(NSDeleteFunctionKey),
            "return": "\r", "enter": "\u{3}", "tab": "\t", "escape": "\u{1b}", "backspace": "\u{8}",
        ]
        if let s = special[c.key] { return (s, mods) }
        if c.key.hasPrefix("f"), let n = Int(c.key.dropFirst()), (1...35).contains(n) {
            return (fn(NSF1FunctionKey + n - 1), mods)
        }
        if let ch = Chord.character(forKey: c.key) { return (ch.lowercased(), mods) }
        return nil
    }
}
