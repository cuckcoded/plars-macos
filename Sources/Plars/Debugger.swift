import AppKit
import PlarsKit

// Debugger panel driving `tinymist dap`.
//
// Flow: initialize -> launch{program, root} -> setBreakpoints (per file) ->
// configurationDone; `stopped` events then trigger stackTrace -> scopes -> variables.

private final class VarNode {
    let name: String
    let value: String
    let type: String
    let reference: Int
    let scope: Bool
    let expensive: Bool
    var children: [VarNode]?
    var loading = false

    init(name: String, value: String, type: String, reference: Int, scope: Bool, expensive: Bool) {
        self.name = name
        self.value = value
        self.type = type
        self.reference = reference
        self.scope = scope
        self.expensive = expensive
    }
}

final class DebugPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    let view = NSView()
    private weak var window: MainWindow?
    private var dap: DAPClient?
    private var stopped = false
    private var threadId = 1
    private var frameId: Int?
    /// tinymist always pauses at document start but only reports it with
    /// `stopOnEntry: true`, so we always ask for it and skip it if unwanted.
    private var skipEntryStop = false
    /// Requests the adapter answered with "method not found" (tinymist 0.15
    /// has no stepping or pause yet); their buttons get disabled.
    private var unsupported = Set<String>()
    private var frames: [JSON] = []
    private var buttons: [(String, NSButton)] = []
    private let stopOnEntry = NSButton(checkboxWithTitle: "Stop on entry", target: nil, action: nil)
    private let status = dimLabel("")
    private let stackTable = NSTableView()
    private let varOutline = NSOutlineView()
    private var scopes: [VarNode] = []
    private let console = NSTextView()
    private let entry = NSTextField()

    init(window: MainWindow) {
        self.window = window
        super.init()
        build()
    }

    private func build() {
        let defs: [(String, String, String, (DebugPanel) -> Void)] = [
            ("start", "play.fill", "Start / Continue (F5)", { $0.startOrContinue() }),
            ("next", "arrow.right", "Step Over (F10)", { $0.step("next") }),
            ("stepIn", "arrow.down", "Step Into (F11)", { $0.step("stepIn") }),
            ("stepOut", "arrow.up", "Step Out (Shift+F11)", { $0.step("stepOut") }),
            ("pause", "pause.fill", "Pause", { $0.pause() }),
            ("stop", "stop.fill", "Stop (Shift+F5)", { $0.stop() }),
        ]
        var barViews: [NSView] = []
        for (key, icon, tip, action) in defs {
            let b = iconButton(icon, tip) { [weak self] in if let self { action(self) } }
            buttons.append((key, b))
            barViews.append(b)
        }
        status.lineBreakMode = .byTruncatingTail
        barViews += [stopOnEntry, status, spacer()]
        let bar = hstack(barViews, spacing: 2)
        bar.setCustomSpacing(12, after: buttons.last!.1)
        bar.setCustomSpacing(12, after: stopOnEntry)
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)

        // call stack
        let col = NSTableColumn(identifier: .init("frame"))
        stackTable.addTableColumn(col)
        stackTable.headerView = nil
        stackTable.rowHeight = 20
        stackTable.style = .sourceList
        stackTable.dataSource = self
        stackTable.delegate = self

        // variables: a lazily-loaded tree; children are fetched when a row expands
        let vcol = NSTableColumn(identifier: .init("var"))
        varOutline.addTableColumn(vcol)
        varOutline.outlineTableColumn = vcol
        varOutline.headerView = nil
        varOutline.rowHeight = 20
        varOutline.dataSource = self
        varOutline.delegate = self
        varOutline.selectionHighlightStyle = .none

        console.isEditable = false
        console.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        console.textContainerInset = NSSize(width: 6, height: 4)
        console.isVerticallyResizable = true
        console.autoresizingMask = [.width]
        console.textContainer?.widthTracksTextView = true
        entry.placeholderString = "Evaluate a Typst expression in the current frame…"
        entry.delegate = self
        entry.target = self
        entry.action = #selector(evaluateEntry)
        let consoleScroll = scroller(console)
        let consoleBox = NSView()
        consoleScroll.translatesAutoresizingMaskIntoConstraints = false
        entry.translatesAutoresizingMaskIntoConstraints = false
        consoleBox.addSubview(consoleScroll)
        consoleBox.addSubview(entry)
        NSLayoutConstraint.activate([
            consoleScroll.topAnchor.constraint(equalTo: consoleBox.topAnchor),
            consoleScroll.leadingAnchor.constraint(equalTo: consoleBox.leadingAnchor),
            consoleScroll.trailingAnchor.constraint(equalTo: consoleBox.trailingAnchor),
            entry.topAnchor.constraint(equalTo: consoleScroll.bottomAnchor, constant: 2),
            entry.leadingAnchor.constraint(equalTo: consoleBox.leadingAnchor, constant: 2),
            entry.trailingAnchor.constraint(equalTo: consoleBox.trailingAnchor, constant: -2),
            entry.bottomAnchor.constraint(equalTo: consoleBox.bottomAnchor, constant: -2),
        ])

        let split = ProportionalSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.fractions = [0.34, 0.67]
        split.addArrangedSubview(titled("Call Stack", scroller(stackTable)))
        split.addArrangedSubview(titled("Variables", scroller(varOutline)))
        split.addArrangedSubview(titled("Debug Console", consoleBox))

        let sep = separator()
        for v in [bar, sep, split] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.topAnchor.constraint(equalTo: sep.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        updateButtons()
    }

    // MARK: session control

    var active: Bool { dap?.alive ?? false }
    var isStopped: Bool { stopped }
    var statusText: String { status.stringValue }
    var consoleText: String { console.string }
    var frameCount: Int { frames.count }

    func startOrContinue() {
        if active {
            if stopped { resume("continue") }
        } else {
            start()
        }
    }

    private func start() {
        guard let win = window else { return }
        guard let tinymist = win.tinymist, let program = win.debugTarget() else {
            print("No Typst file to debug (and tinymist is required).\n")
            return
        }
        // saving may ask first (a file changed on disk); launch once it's done
        win.saveAll { [weak self] ok in
            if ok { self?.launch(tinymist: tinymist, program: program) }
        }
    }

    private func launch(tinymist: String, program: String) {
        guard let win = window, dap?.alive != true else { return }
        let root = win.projectRoot ?? Paths.parent(program)
        console.string = ""
        print("Launching debugger for \(Paths.relative(program, to: root))\n")
        let d: DAPClient
        do {
            d = try DAPClient(tinymist: tinymist, cwd: root) { [weak self] ev in self?.onEvent(ev) }
        } catch {
            print("could not start tinymist dap: \(error)\n")
            return
        }
        dap = d
        skipEntryStop = stopOnEntry.state != .on
        d.request("initialize", ["clientID": "plars", "adapterID": "typst", "pathFormat": "path",
                                 "linesStartAt1": true, "columnsStartAt1": true, "supportsVariableType": true],
                  logFailure("initialize"))
        // Breakpoints sent before tinymist reaches its entry pause are silently
        // dropped, so the session is configured when the `entry` stop arrives.
        d.request("launch", ["program": JSON(program), "root": JSON(root), "stopOnEntry": true], logFailure("launch"))
        status.stringValue = "Running…"
        updateButtons()
    }

    private func logFailure(_ what: String) -> DAPClient.Callback {
        { [weak self] ok, _, msg in
            if !ok { self?.print("\(what) failed: \(msg)\n") }
        }
    }

    /// Send the breakpoints of `path` (or of every file).
    func sendBreakpoints(path only: String? = nil) {
        guard let dap, dap.alive, let win = window else { return }
        for (path, lines) in win.allBreakpoints() {
            if let only, only != path { continue }
            let bps = JSON.array(lines.map { ["line": JSON($0 + 1)] })
            dap.request("setBreakpoints", ["source": ["path": JSON(path), "name": JSON(Paths.basename(path))], "breakpoints": bps],
                        logFailure("setBreakpoints"))
        }
    }

    func step(_ kind: String) {
        if active && stopped { resume(kind) }
    }

    private func resume(_ kind: String) {
        guard let dap else { return }
        stopped = false
        window?.clearExecLocation()
        status.stringValue = "Running…"
        updateButtons()
        dap.request(kind, ["threadId": JSON(threadId)]) { [weak self] ok, _, msg in
            guard let self, !ok else { return }
            if msg.contains("not found") {
                // still paused where we were
                self.unsupported.insert(kind)
                self.print("tinymist's debug adapter does not support “\(kind)” yet — set breakpoints and use Continue instead.\n")
                self.stopped = true
                self.status.stringValue = "Paused"
                self.updateButtons()
            } else {
                self.print("\(kind): \(msg)\n")
            }
        }
    }

    private func pause() {
        guard active, !stopped, let dap else { return }
        dap.request("pause", ["threadId": JSON(threadId)]) { [weak self] ok, _, msg in
            guard let self, !ok else { return }
            if msg.contains("not found") {
                self.unsupported.insert("pause")
                self.updateButtons()
            }
            self.print("pause: \(msg)\n")
        }
    }

    /// End the session. When quitting, `waiting` ends it here and now, since
    /// the reply to "disconnect" (and a delayed kill) would never come.
    func stop(waiting: Bool = false) {
        guard let dap, dap.alive else { return }
        dap.request("disconnect", ["terminateDebuggee": true]) { _, _, _ in
            after(0.3) { dap.kill() }
        }
        if waiting { dap.finish(within: 0.3) }
    }

    private func onExit() {
        dap = nil
        stopped = false
        window?.clearExecLocation()
        frames = []
        stackTable.reloadData()
        scopes = []
        varOutline.reloadData()
        status.stringValue = "Session ended"
        print("Debug session ended.\n")
        updateButtons()
    }

    private func updateButtons() {
        let (active, stopped) = (self.active, self.stopped)
        for (key, b) in buttons {
            if unsupported.contains(key) {
                b.isEnabled = false
                b.toolTip = "Not supported by tinymist's debug adapter yet"
                continue
            }
            switch key {
            case "start": b.isEnabled = !active || stopped
            case "next", "stepIn", "stepOut": b.isEnabled = active && stopped
            case "pause": b.isEnabled = active && !stopped
            default: b.isEnabled = active
            }
            if key == "start" { b.toolTip = active ? "Continue (F5)" : "Start Debugging (F5)" }
        }
        entry.isEnabled = active
        window?.debugStateChanged(active: active, stopped: stopped)
    }

    // MARK: events

    private func onEvent(_ ev: DAPEvent) {
        switch ev {
        case let .log(line): window?.log(line)
        case .exit: onExit()
        case let .event(name, body):
            switch name {
            case "stopped":
                if body["reason"].string == "entry" {
                    sendBreakpoints()
                    dap?.request("configurationDone", .null, logFailure("configurationDone"))
                    if skipEntryStop {
                        skipEntryStop = false
                        stopped = true
                        resume("continue")
                        return
                    }
                }
                stopped = true
                if let t = body["threadId"].int { threadId = t }
                let reason = body["description"].string ?? body["reason"].string ?? ""
                status.stringValue = "Paused: \(reason)"
                print("⏸ \(reason)\n")
                updateButtons()
                dap?.request("stackTrace", ["threadId": JSON(threadId), "startFrame": 0, "levels": 50]) { [weak self] ok, body, msg in
                    self?.onStack(ok, body, msg)
                }
            case "continued":
                stopped = false
                updateButtons()
            case "output":
                print(body["output"].str)
            case "exited", "terminated":
                if name == "exited" { print("Document finished (exit code \(body["exitCode"].int ?? 0)).\n") }
                if let dap { after(0.2) { dap.kill() } }
            default: break
            }
        }
    }

    private func onStack(_ ok: Bool, _ body: JSON, _ msg: String) {
        guard ok else {
            frames = []
            stackTable.reloadData()
            print("stackTrace: \(msg)\n")
            return
        }
        frames = body["stackFrames"].arr
        stackTable.reloadData()
        if !frames.isEmpty {
            stackTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            selectFrame(0)
        }
    }

    private func selectFrame(_ idx: Int) {
        guard idx >= 0, idx < frames.count, let dap else { return }
        let frame = frames[idx]
        let id = frame["id"].int
        frameId = id
        if let src = frame["source"]["path"].string {
            let line = max((frame["line"].int ?? 1) - 1, 0)
            let col = max((frame["column"].int ?? 1) - 1, 0)
            window?.showExecLocation(src, line: line, column: col)
        }
        scopes = []
        varOutline.reloadData()
        dap.request("scopes", ["frameId": id.map { JSON($0) } ?? .null]) { [weak self] ok, body, _ in
            guard let self, ok else { return }
            self.scopes = body["scopes"].arr.map { s in
                VarNode(name: s["name"].str, value: s["namedVariables"].int.map { "\($0) items" } ?? "", type: "",
                        reference: s["variablesReference"].int ?? 0, scope: true, expensive: s["expensive"].bool ?? false)
            }
            self.varOutline.reloadData()
            // expand cheap scopes (arguments, locals); leave Globals collapsed
            for s in self.scopes where !s.expensive && s.reference > 0 { self.varOutline.expandItem(s) }
        }
    }

    private func fetchChildren(_ node: VarNode) {
        guard !node.loading, node.children == nil, let dap else { return }
        node.loading = true
        dap.request("variables", ["variablesReference": JSON(node.reference)]) { [weak self] ok, body, _ in
            guard let self else { return }
            node.loading = false
            node.children = ok ? body["variables"].arr.map { v in
                VarNode(name: v["name"].str, value: v["value"].str, type: v["type"].str,
                        reference: v["variablesReference"].int ?? 0, scope: false, expensive: false)
            } : []
            let expanded = self.varOutline.isItemExpanded(node)
            self.varOutline.reloadItem(node, reloadChildren: true)
            if expanded { self.varOutline.expandItem(node) }
        }
    }

    // MARK: console

    func print(_ text: String) {
        guard !text.isEmpty else { return }
        let atEnd = (console.enclosingScrollView?.verticalScroller?.floatValue ?? 1) > 0.98
        console.textStorage?.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.textColor,
        ]))
        if atEnd { console.scrollToEndOfDocument(nil) }
    }

    @objc private func evaluateEntry() {
        let expr = entry.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.stringValue = ""
        guard let dap, !expr.isEmpty else { return }
        print("› \(expr)\n")
        var args: JSON = ["expression": JSON(expr), "context": "repl"]
        if let f = frameId { args["frameId"] = JSON(f) }
        dap.request("evaluate", args) { [weak self] ok, body, msg in
            guard let self else { return }
            if ok {
                let t = body["type"].string.map { "  (\($0))" } ?? ""
                self.print("\(body["result"].str)\(t)\n")
            } else {
                self.print("error: \(msg)\n")
            }
        }
    }

    // MARK: call stack table

    func numberOfRows(in tableView: NSTableView) -> Int { frames.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let f = frames[row]
        let name = label(f["name"].string ?? "?", size: 12)
        let loc = f["source"]["path"].string.map { "\(Paths.basename($0)):\(f["line"].int ?? 0)" } ?? ""
        let row = hstack([name, spacer(), dimLabel(loc, size: 11)], spacing: 8)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        return row
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if stackTable.selectedRow >= 0 { selectFrame(stackTable.selectedRow) }
    }

    // MARK: variables outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? VarNode else { return scopes.count }
        if node.children == nil { fetchChildren(node) }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? VarNode else { return scopes[index] }
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? VarNode).map { $0.reference > 0 } ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? VarNode else { return nil }
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        if node.scope {
            let name = label(node.name, size: 12, weight: .semibold)
            return hstack([name, spacer(), dimLabel(node.value, size: 11)], spacing: 8)
        }
        let name = label("\(node.name):", size: 12)
        name.font = mono
        let value = label(node.value.replacingOccurrences(of: "\n", with: " "), size: 12)
        value.font = mono
        value.toolTip = node.value
        let type = dimLabel(node.type, size: 11)
        return hstack([name, value, spacer(), type], spacing: 8)
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? VarNode, node.children == nil { fetchChildren(node) }
    }
}

private func titled(_ title: String, _ child: NSView) -> NSView {
    let v = NSView()
    let l = label(title, size: 11, weight: .semibold, color: .secondaryLabelColor)
    l.translatesAutoresizingMaskIntoConstraints = false
    child.translatesAutoresizingMaskIntoConstraints = false
    v.addSubview(l)
    v.addSubview(child)
    NSLayoutConstraint.activate([
        l.topAnchor.constraint(equalTo: v.topAnchor, constant: 4),
        l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 8),
        l.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -8),
        child.topAnchor.constraint(equalTo: l.bottomAnchor, constant: 2),
        child.leadingAnchor.constraint(equalTo: v.leadingAnchor),
        child.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        child.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        v.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
    ])
    return v
}
