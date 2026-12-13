import AppKit
import PlarsKit
import PlarsCore

// `Plars --smoke-test <project>`: open the project and exercise the app the
// way a person would — editing, the preview, the panels, tinymist, Git, the
// debugger, Typst Universe, the preferences — saving a screenshot of each
// window and a JSON report to $PLARS_SMOKE_OUT, then quit. The exit status is
// 1 if a required check failed. Checks that need tinymist or the network are
// recorded but never fail the run.

final class SmokeTest {
    private struct Step {
        let name: String
        let required: Bool
        let timeout: Double
        let run: (@escaping (Bool, String) -> Void) -> Void
    }

    private let project: String
    private weak var app: AppDelegate?
    private var win: MainWindow!
    private let out: String
    private var steps: [Step] = []
    private var results: [JSON] = []
    private var failed: [String] = []
    private var shots: [String] = []
    private let started = Date()

    init(project: String, app: AppDelegate) {
        self.project = realPath(project) // the window keeps resolved paths (/private/var/…)
        self.app = app
        out = ProcessInfo.processInfo.environment["PLARS_SMOKE_OUT"] ?? Paths.join(FileManager.default.currentDirectoryPath, "smoke")
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    }

    // MARK: running

    func start() {
        print("smoke: Plars \(Plars.version), Typst \(TypstCore.typstVersion), project \(project)")
        define()
        next()
    }

    private func step(_ name: String, required: Bool = true, timeout: Double = 30, _ run: @escaping (@escaping (Bool, String) -> Void) -> Void) {
        steps.append(Step(name: name, required: required, timeout: timeout, run: run))
    }

    private func next() {
        guard !steps.isEmpty else { return finish() }
        let s = steps.removeFirst()
        print("smoke: \(s.name)…")
        let t0 = Date()
        var done = false
        let complete = { [weak self] (ok: Bool, detail: String) in
            guard let self, !done else { return }
            done = true
            let secs = Date().timeIntervalSince(t0)
            print("smoke:   \(ok ? "ok" : (s.required ? "FAILED" : "not ok (optional)")) — \(detail) (\(String(format: "%.1f", secs)) s)")
            self.results.append(["name": JSON(s.name), "ok": JSON(ok), "required": JSON(s.required), "detail": JSON(detail),
                                 "seconds": JSON((secs * 10).rounded() / 10)])
            if !ok && s.required { self.failed.append(s.name) }
            DispatchQueue.main.async { self.next() }
        }
        s.run(complete)
        after(s.timeout) { complete(false, "timed out after \(Int(s.timeout)) s") }
    }

    /// Poll `cond` until it holds (true) or `timeout` passes (false).
    private func wait(_ timeout: Double, _ cond: @escaping () -> Bool, _ done: @escaping (Bool) -> Void) {
        let end = Date().addingTimeInterval(timeout)
        func poll() {
            if cond() { return done(true) }
            if Date() > end { return done(false) }
            after(0.1, poll)
        }
        poll()
    }

    private func finish() {
        let elapsed = Date().timeIntervalSince(started)
        let report: JSON = [
            "version": JSON(Plars.version),
            "typst": JSON(TypstCore.typstVersion),
            "tinymist": win?.tinymist.map { JSON($0) } ?? .null,
            "macos": JSON(ProcessInfo.processInfo.operatingSystemVersionString),
            "seconds": JSON(elapsed.rounded()),
            "passed": JSON(results.filter { $0["ok"].bool == true }.count),
            "failed_required": JSON.array(failed.map { JSON($0) }),
            "screenshots": JSON.array(shots.map { JSON($0) }),
            "steps": JSON.array(results),
        ]
        try? report.serialized(pretty: true).write(toFile: Paths.join(out, "report.json"), atomically: true, encoding: .utf8)
        print("smoke: \(results.count) checks, \(failed.count) required failed\(failed.isEmpty ? "" : ": " + failed.joined(separator: ", "))")
        for w in app?.windows ?? [] { w.shutdown(quitting: true) }
        exit(failed.isEmpty ? 0 : 1)
    }

    // MARK: screenshots

    /// A PNG of `window` in the output folder.
    private func snap(_ window: NSWindow?, _ name: String) {
        guard let window else { return }
        window.displayIfNeeded()
        let file = Paths.join(out, name + ".png")
        if let img = SmokeTest.capture(window), let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: file))
            shots.append(name + ".png")
            return
        }
        // without the window server's picture, AppKit's own drawing of the views
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: file))
            shots.append(name + ".png")
        }
    }

    /// The window as the window server shows it (an app may always capture its own windows).
    private static func capture(_ window: NSWindow) -> CGImage? {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(sym, to: Create.self)
        // optionIncludingWindow = 8; boundsIgnoreFraming = 1 | bestResolution = 8
        return create(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue()
    }

    private func settle(_ seconds: Double = 0.6, _ f: @escaping () -> Void) { after(seconds, f) }

    private func window<T>(of type: T.Type) -> NSWindow? {
        NSApp.windows.first { $0.windowController is T && $0.isVisible }
    }

    // MARK: key events

    private func key(_ chars: String, code: UInt16, mods: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: win.window?.windowNumber ?? 0, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    private func type(_ page: EditorPage, _ keys: [(String, UInt16)]) {
        for (c, code) in keys {
            if let e = key(c, code: code), !page.handleKey(e, equivalent: false) { page.textView.keyDown(with: e) }
        }
    }

    // MARK: the checks

    private var page: EditorPage { win.current! }

    private func insertAtEnd(_ s: String) {
        insert(s, at: (page.textView.string as NSString).length)
    }

    private func insert(_ s: String, at location: Int) {
        let tv = page.textView
        tv.setSelectedRange(NSRange(location: location, length: 0))
        tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private var hasTinymist: Bool { win.tinymist != nil }

    private func define() {
        let main = Paths.join(project, "main.typ")
        var original = ""

        step("open the project", timeout: 20) { done in
            guard let app = self.app else { return done(false, "no app") }
            self.win = app.newWindow()
            self.win.smokeAnswers = .alertThirdButtonReturn // discard on close
            self.win.showWindow(nil)
            self.win.window?.setFrame(NSRect(x: 40, y: 40, width: 1440, height: 900), display: true)
            self.win.openFolder(self.project, openMain: true)
            self.wait(10, { self.win.current?.path.hasSuffix("main.typ") == true }) { ok in
                original = self.win.current?.string ?? ""
                self.settle(1) {
                    self.snap(self.win.window, "01-window")
                    done(ok, ok ? "main.typ open, \(self.win.fileTree.outline.numberOfRows) rows in the file tree, title “\(self.win.window?.title ?? "")”" : "main.typ did not open")
                }
            }
        }

        step("syntax highlighting") { done in
            guard let storage = self.page.textView.textStorage else { return done(false, "no text storage") }
            var colors = Set<String>(), bold = 0
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, _, _ in
                if let c = attrs[.foregroundColor] as? NSColor { colors.insert(c.description) }
                if let f = attrs[.font] as? NSFont, f.fontDescriptor.symbolicTraits.contains(.bold) { bold += 1 }
            }
            done(colors.count >= 4, "\(colors.count) colours, \(bold) bold runs")
        }

        step("built-in preview renders the pages", timeout: 90) { done in
            self.wait(80, { self.win.preview.pages.pageCount > 0 && self.win.preview.pages.renderedCount > 0 }) { ok in
                self.settle(0.8) {
                    self.snap(self.win.window, "02-preview")
                    let p = self.win.preview.pages
                    done(ok, "\(p.pageCount) page(s), \(p.renderedCount) rendered, mode \(self.win.preview.mode), title “\(self.win.preview.title)”")
                }
            }
        }

        step("preview zoom") { done in
            let p = self.win.preview.pages
            p.zoomForTest(1.2)
            self.wait(3, { p.zoomTitle != "Fit" }) { zoomed in
                let title = p.zoomTitle
                p.zoomForTest(nil)
                self.wait(3, { p.zoomTitle == "Fit" }) { fit in done(zoomed && fit, "zoomed to \(title), back to Fit") }
            }
        }

        step("preview tiles a big page zoomed to 800%", timeout: 120) { done in
            let p = self.win.preview.pages
            // The sample's page (12 cm wide) at 800% fits one image on a 1x
            // display, so make it 40 × 60 cm for this step: too big for one
            // image on any display. Undone at the end.
            let after = (self.page.string as NSString).range(of: "#set text(size: 11pt)\n")
            guard after.location != NSNotFound else { return done(false, "the sample changed: no “#set text” line") }
            self.insert("#set page(width: 40cm, height: 60cm)\n", at: NSMaxRange(after))
            self.wait(30, { p.widestPage > 1000 && p.errorText == nil }) { big in
                p.zoomForTest(100) // clamped to the largest zoom
                self.wait(40, { p.zoomTitle == "800%" && p.tileCount > 0 }) { tiled in
                    self.settle(1.0) {
                        self.snap(self.win.window, "02b-preview-800")
                        let tiles = p.tileCount, largest = p.largestImagePixels
                        p.zoomForTest(nil)
                        self.page.runCommand("edit.undo")
                        self.wait(30, { p.zoomTitle == "Fit" && p.widestPage < 400 && p.tileCount == 0 && p.renderedCount > 0 }) { back in
                            let restored = self.page.string == original
                            // no one image over the whole-page budget (16 Mpx)
                            done(big && tiled && back && restored && largest <= 16 << 20,
                                 "page made big: \(big), \(tiles) tiles at 800%, largest image \(largest) px, back to the sample at Fit: \(back && restored)")
                        }
                    }
                }
            }
        }

        step("typing, undo and redo") { done in
            self.insertAtEnd("\nAdded by the smoke test.")
            let typed = self.page.string.hasSuffix("Added by the smoke test.") && self.page.isModified
            self.page.runCommand("edit.undo")
            let undone = self.page.string == original
            self.page.runCommand("edit.redo")
            let redone = self.page.string.hasSuffix("Added by the smoke test.")
            self.win.updateTitle()
            done(typed && undone && redone, "typed \(typed), undone \(undone), redone \(redone), edited mark \(self.win.window?.isDocumentEdited ?? false)")
        }

        step("preview follows the edit", timeout: 30) { done in
            let before = self.win.preview.pages.compileCount
            self.win.compileBitmap()
            self.wait(25, { self.win.preview.pages.compileCount > before && self.win.preview.pages.errorText == nil }) { ok in
                done(ok, "\(self.win.preview.pages.compileCount - before) compile(s)")
            }
        }

        step("compile errors show in the preview", timeout: 40) { done in
            self.insertAtEnd("\n#let broken = (")
            self.wait(30, { self.win.preview.pages.errorText != nil }) { ok in
                let text = self.win.preview.pages.errorText ?? ""
                self.snap(self.win.window, "03-preview-error")
                self.page.runCommand("edit.undo")
                self.wait(20, { self.win.preview.pages.errorText == nil }) { cleared in
                    done(ok && cleared, "“\(text.prefix(80))”, cleared after undo: \(cleared)")
                }
            }
        }

        step("find bar") { done in
            self.page.showFind(replace: true)
            self.page.findBar.field.stringValue = "two"
            self.page.findBar.update()
            self.settle(0.4) {
                self.snap(self.win.window, "04-find")
                let n = self.page.findBar.matchCount
                self.page.hideFind()
                done(n >= 1, "\(n) match(es) for “two”")
            }
        }

        step("multiple carets") { done in
            let tv = self.page.textView
            // “total” is in main.typ three times: select one, then all matches
            let r = (tv.string as NSString).range(of: "total")
            tv.setSelectedRange(r)
            self.page.runCommand("cursor.select-all-matches")
            let n = self.page.model.carets.count
            self.settle(0.4) {
                self.snap(self.win.window, "04b-carets")
                self.page.model.clearCarets()
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                done(n == 3, "\(n) caret(s) on “total”")
            }
        }

        step("save") { done in
            // nobody else wrote the file: no question, and the save happens at once
            // (if one is asked all the same, "Cancel" fails the step without leaving a sheet up)
            self.win.smokeOverwriteAnswer = .cancel
            var answered: Bool?
            self.win.save(self.page) { answered = $0 }
            self.win.smokeOverwriteAnswer = nil
            let disk = Files.readUTF8(main) ?? ""
            done(answered == true && disk == self.page.string && !self.page.isModified,
                 "\(disk.count) characters on disk, saved: \(answered.map { "\($0)" } ?? "not yet"), file date moved under the same text: \(self.page.mtimeMoved)")
        }

        step("save asks before replacing a version changed on disk") { done in
            // another app writes the file while the window stays in front
            let other = "// written elsewhere\n" + (Files.readUTF8(main) ?? "")
            try? Files.writeAtomic(main, other)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: main)
            self.insertAtEnd("\nMine.")
            var cancelled = false, saved = false
            self.win.smokeOverwriteAnswer = .cancel
            self.win.save(self.page) { ok in cancelled = !ok }
            let kept = Files.readUTF8(main) == other
            self.win.smokeOverwriteAnswer = .overwrite
            self.win.save(self.page) { ok in saved = ok }
            let mine = Files.readUTF8(main) == self.page.string
            self.win.smokeOverwriteAnswer = nil
            done(cancelled && kept && saved && mine, "cancel kept theirs: \(cancelled && kept), save anyway wrote mine: \(saved && mine)")
        }

        step("tinymist starts", required: false, timeout: 70) { done in
            guard self.hasTinymist else { return done(false, "tinymist not found") }
            self.wait(60, { self.win.lsp?.ready == true }) { ok in
                done(ok, "\(self.win.tinymist ?? ""), status “\(self.win.compileLabel.stringValue)”")
            }
        }

        step("diagnostics from tinymist", required: false, timeout: 60) { done in
            guard self.win.lsp?.ready == true else { return done(false, "no language server") }
            self.insertAtEnd("\n#undefined-function()")
            self.win.showPanel("problems", toggle: false)
            self.wait(40, { self.win.problems.counts().0 > 0 }) { ok in
                self.settle(0.5) {
                    self.snap(self.win.window, "05-problems")
                    let first = self.win.problems.problems.first.map { "\($0)" } ?? ""
                    self.page.runCommand("edit.undo")
                    done(ok, "\(self.win.problems.counts().0) error(s), status “\(self.win.compileLabel.stringValue)”, \(first.prefix(100))")
                }
            }
        }

        step("completion from tinymist", required: false, timeout: 40) { done in
            guard self.win.lsp?.ready == true else { return done(false, "no language server") }
            self.insertAtEnd("\n#tex")
            self.page.completion.trigger(manual: true)
            self.wait(25, { self.page.completion.visibleLabels.contains { $0.hasPrefix("text") } }) { ok in
                let labels = self.page.completion.visibleLabels.prefix(6).joined(separator: ", ")
                self.page.completion.hide()
                self.page.runCommand("edit.undo")
                done(ok, labels.isEmpty ? "no items" : labels)
            }
        }

        step("outline from tinymist", required: false, timeout: 30) { done in
            guard self.win.lsp?.ready == true else { return done(false, "no language server") }
            self.win.showSidebarTab("outline")
            self.win.refreshOutline()
            self.wait(20, { self.win.outline.items.count >= 2 }) { ok in
                self.snap(self.win.window, "06-outline")
                done(ok, "\(self.win.outline.items.count) item(s)")
            }
        }

        step("export PDF with tinymist", required: false, timeout: 60) { done in
            guard self.win.lsp?.ready == true else { return done(false, "no language server") }
            self.win.export("pdf", failed: { msg in done(false, "export failed: \(msg.prefix(200))") }) { path in
                let size = Files.size(path)
                done(size > 0, "\(Paths.basename(path)), \(size) bytes")
            }
        }

        step("tinymist web preview", required: false, timeout: 60) { done in
            guard self.win.lsp?.ready == true else { return done(false, "no language server") }
            self.win.settings.set("preview_renderer") { $0.previewRenderer = "tinymist" }
            self.wait(40, { self.win.preview.mode == "web" && (self.win.preview.currentURL ?? "").hasPrefix("http://127.0.0.1") }) { ok in
                self.settle(4) {
                    self.snap(self.win.window, "07-web-preview")
                    let url = self.win.preview.currentURL ?? "none"
                    let msg = self.win.preview.mode == "empty" ? " (\(self.win.preview.messageTitle))" : ""
                    self.win.settings.set("preview_renderer") { $0.previewRenderer = "bitmap" }
                    self.wait(10, { self.win.preview.mode == "bitmap" }) { back in done(ok && back, "\(url)\(msg)") }
                }
            }
        }

        step("project search") { done in
            self.win.showSidebarTab("search")
            self.win.search.focus(with: "total")
            self.win.search.run()
            self.wait(10, { let s = self.win.search.summary.stringValue; return !s.isEmpty && s != "Searching…" }) { ok in
                self.snap(self.win.window, "08-search")
                // “total” is on two lines of main.typ, three times
                done(ok && self.win.search.summary.stringValue.hasPrefix("3 result"), self.win.search.summary.stringValue)
            }
        }

        step("symbol library", timeout: 30) { done in
            self.win.showSidebarTab("symbols")
            self.win.symbols.load()
            self.wait(20, { self.win.symbols.shown.count > 100 }) { ok in
                self.snap(self.win.window, "09-symbols")
                let before = self.page.string
                self.page.insertSymbol(name: "arrow.r", glyph: "→")
                let inserted = self.page.string != before
                self.page.runCommand("edit.undo")
                done(ok && inserted, "\(self.win.symbols.shown.count) symbols, inserted arrow.r: \(inserted)")
            }
        }

        step("documentation index", required: false, timeout: 45) { done in
            self.win.showSidebarTab("docs")
            self.win.docsIndex.load()
            self.wait(40, { self.win.docsIndex.nodeCount > 0 }) { ok in
                self.snap(self.win.window, "10-docs-index")
                self.win.showSidebarTab("files")
                done(ok, "\(self.win.docsIndex.nodeCount) section(s)")
            }
        }

        step("Git panel", timeout: 30) { done in
            guard Git.executable != nil else { return done(false, "git not installed") }
            self.win.showPanel("git", toggle: false)
            self.wait(20, { self.win.git.isRepo && self.win.git.changeCount >= 1 && self.win.git.commitCount >= 1 }) { ok in
                self.settle(0.6) {
                    self.snap(self.win.window, "11-git")
                    done(ok, "\(self.win.git.changeCount) change(s), \(self.win.git.commitCount) commit(s), branch \(self.win.git.summary() ?? "none")")
                }
            }
        }

        step("Git commit", timeout: 30) { done in
            guard self.win.git.isRepo else { return done(false, "no repository") }
            self.win.git.setMessageForTest("Smoke test commit")
            self.win.git.commitForTest()
            self.wait(20, { !self.win.git.isBusy && self.win.git.changeCount == 0 && self.win.git.commitCount >= 2 }) { ok in
                done(ok, "status “\(self.win.git.statusText)”, \(self.win.git.commitCount) commit(s)")
            }
        }

        step("breakpoints and the debugger", required: false, timeout: 40) { done in
            self.page.toggleBreakpoint(line: 18)
            let bps = self.win.allBreakpoints().values.reduce(0) { $0 + $1.count }
            guard self.hasTinymist else { return done(false, "\(bps) breakpoint(s); tinymist not found") }
            self.win.showPanel("debug", toggle: false)
            self.win.debugPanel.startOrContinue()
            self.wait(25, { self.win.debugPanel.statusText.hasPrefix("Paused") || self.win.debugPanel.consoleText.contains("ended") || self.win.debugPanel.consoleText.contains("failed") }) { ok in
                self.settle(0.5) {
                    self.snap(self.win.window, "12-debugger")
                    let status = self.win.debugPanel.statusText
                    let console = self.win.debugPanel.consoleText.replacingOccurrences(of: "\n", with: " ⏎ ").suffix(160)
                    self.win.debugPanel.stop()
                    self.page.toggleBreakpoint(line: 18)
                    self.wait(10, { !self.win.debugPanel.active }) { _ in
                        done(ok && status.hasPrefix("Paused"), "\(bps) breakpoint(s), status “\(status)”, console: \(console)")
                    }
                }
            }
        }

        step("log panel", required: false) { done in
            self.win.showPanel("log", toggle: false)
            self.settle(0.3) {
                self.snap(self.win.window, "13-log")
                done(!self.win.logPanel.lines.isEmpty, "\(self.win.logPanel.lines.count) line(s)")
            }
        }

        step("Vim keymap") { done in
            self.win.settings.set("keymap") { $0.keymap = "vim" }
            self.settle(0.3) {
                guard let vim = self.page.vim else { return done(false, "no Vim engine after choosing the Vim keymap") }
                self.win.window?.makeFirstResponder(self.page.textView)
                let before = self.page.string
                // gg, x deletes the first character; u brings it back
                self.type(self.page, [("\u{1b}", 53), ("g", 5), ("g", 5), ("x", 7)])
                let deleted = self.page.string == String(before.dropFirst())
                self.type(self.page, [("u", 32)])
                let restored = self.page.string == before
                let mode = "\(vim.mode)"
                self.snap(self.win.window, "14-vim")
                self.win.settings.set("keymap") { $0.keymap = "default" }
                self.settle(0.3) {
                    done(deleted && restored && mode == "normal" && self.page.vim == nil, "x deleted: \(deleted), u restored: \(restored), mode \(mode)")
                }
            }
        }

        step("tabs") { done in
            let tpl = Paths.join(self.project, "template.typ")
            _ = self.win.openFile(tpl)
            let two = self.win.pages.count == 2 && self.win.current?.path == tpl
            self.win.run("win.next-tab")
            let switched = self.win.current?.path == main
            self.snap(self.win.window, "15-tabs")
            if let p = self.win.findPage(tpl) {
                self.win.close(page: p) { _ in
                    done(two && switched && self.win.pages.count == 1, "opened template.typ: \(two), next tab: \(switched), closed: \(self.win.pages.count == 1)")
                }
            } else {
                done(false, "template.typ did not open")
            }
        }

        step("sidebar, panel and detached preview") { done in
            self.win.run("win.toggle-sidebar")
            let hidden = !self.win.sidebarVisible
            self.win.run("win.toggle-sidebar")
            let shown = self.win.sidebarVisible
            self.win.preview.onDetach()
            self.wait(3, { self.win.previewDetached }) { detached in
                self.settle(1) {
                    self.snap(NSApp.windows.first { $0.title.hasPrefix("Preview") && $0.isVisible }, "16-detached-preview")
                    self.win.preview.onDetach()
                    self.wait(3, { !self.win.previewDetached }) { back in
                        done(hidden && shown && detached && back, "sidebar toggles: \(hidden && shown), detached: \(detached), reattached: \(back)")
                    }
                }
            }
        }

        step("Typst Universe", required: false, timeout: 75) { done in
            self.win.showUniverse(.all)
            guard let w = self.window(of: UniverseWindow.self), let u = w.windowController as? UniverseWindow else { return done(false, "no window") }
            self.wait(60, { u.packageCount > 0 }) { ok in
                guard ok else {
                    self.snap(w, "17-universe")
                    w.close()
                    return done(false, "package list did not load (state \(u.state))")
                }
                u.searchForTest("cetz")
                let hits = u.resultCount
                self.settle(2) {
                    self.snap(w, "17-universe")
                    u.showFirstResultForTest()
                    self.settle(5) {
                        self.snap(w, "18-universe-package")
                        let shown = u.shownPackage
                        u.open(shelf: .local)
                        self.settle(1) {
                            self.snap(w, "19-universe-local")
                            w.close()
                            done(hits > 0 && shown != nil, "\(u.packageCount) packages, \(hits) for “cetz”, showed \(shown ?? "no package page")")
                        }
                    }
                }
            }
        }

        step("preferences and shortcuts windows") { done in
            PreferencesWindow.show()
            self.settle(0.8) {
                self.snap(PreferencesWindow.current?.window, "20-preferences")
                PreferencesWindow.current?.select(tab: "Typst")
                self.settle(0.5) {
                    self.snap(PreferencesWindow.current?.window, "21-preferences-typst")
                    PreferencesWindow.current?.close()
                    ShortcutsWindow.show()
                    self.settle(0.6) {
                        self.snap(ShortcutsWindow.current?.window, "22-shortcuts")
                        let ok = ShortcutsWindow.current?.window?.isVisible == true
                        ShortcutsWindow.current?.close()
                        done(ok, "shown")
                    }
                }
            }
        }

        step("documentation window", required: false, timeout: 40) { done in
            self.win.showDocs(Plars.docsURL)
            guard let d = DocsWindow.current else { return done(false, "no window") }
            self.wait(30, { !d.web.isLoading && d.web.url != nil && (d.web.title ?? "").count > 0 }) { ok in
                self.settle(1) {
                    self.snap(d.window, "23-docs")
                    let t = d.web.title ?? ""
                    d.close()
                    done(ok, "“\(t)”")
                }
            }
        }

        step("closing with unsaved changes asks first") { done in
            self.insertAtEnd("\nnot saved")
            let disk = Files.readUTF8(main) ?? ""
            let unsaved = self.win.hasUnsaved
            self.win.window?.performClose(nil) // the smoke test answers Discard
            self.wait(5, { self.app?.windows.isEmpty == true }) { closed in
                let kept = Files.readUTF8(main) == disk
                done(unsaved && closed && kept, "unsaved: \(unsaved), closed: \(closed), file untouched: \(kept)")
            }
        }

        step("open a file from the command line") { done in
            guard let app = self.app else { return done(false, "no app") }
            app.open([main])
            self.wait(10, { app.windows.first?.current?.path == main }) { ok in
                if let w = app.windows.first { self.win = w; w.smokeAnswers = .alertThirdButtonReturn }
                self.settle(1.5) {
                    self.snap(app.windows.first?.window, "24-reopened")
                    done(ok, "\(app.windows.count) window(s), project \(app.windows.first?.projectRoot.map(Paths.basename) ?? "none")")
                }
            }
        }
    }
}
