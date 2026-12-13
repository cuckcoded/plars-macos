import AppKit
import PlarsKit

// The Git panel: the branch, fetch/pull/push, a commit box, the changed
// files with their staging boxes, and the history as a graph. Clicking a
// file or a commit shows its diff.

private let lane: CGFloat = 14
private let rowHeight: CGFloat = 26
/// Adwaita's palette
private let laneColors: [NSColor] = [
    NSColor(srgbRed: 0.21, green: 0.52, blue: 0.89, alpha: 1), NSColor(srgbRed: 0.90, green: 0.38, blue: 0.0, alpha: 1),
    NSColor(srgbRed: 0.18, green: 0.76, blue: 0.49, alpha: 1), NSColor(srgbRed: 0.57, green: 0.25, blue: 0.67, alpha: 1),
    NSColor(srgbRed: 0.96, green: 0.83, blue: 0.18, alpha: 1), NSColor(srgbRed: 0.88, green: 0.11, blue: 0.14, alpha: 1),
    NSColor(srgbRed: 0.53, green: 0.37, blue: 0.24, alpha: 1), NSColor(srgbRed: 0.11, green: 0.44, blue: 0.85, alpha: 1),
]

func severityColor(_ s: Git.Severity) -> NSColor {
    switch s {
    case .success: return .systemGreen
    case .warning: return .systemOrange
    case .error: return .systemRed
    }
}

/// The real path, as git names it (`/private/var/…`, not `/var/…`).
func realPath(_ path: String) -> String {
    guard let r = realpath(path, nil) else { return path }
    defer { free(r) }
    return String(cString: r)
}

/// One row of the commit graph.
private final class GraphCell: NSView {
    var row: Git.Row?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let row else { return }
        let h = bounds.height, mid = h / 2
        let x = { (i: Int) in CGFloat(i) * lane + lane / 2 }
        let color = { (i: Int) in laneColors[i % laneColors.count].setStroke() }
        // upper half coloured by the lane it comes from, lower half by the lane it goes to
        for p in row.top {
            color(p.from)
            let path = NSBezierPath()
            path.lineWidth = 2
            path.move(to: NSPoint(x: x(p.from), y: 0))
            path.curve(to: NSPoint(x: x(p.to), y: mid), controlPoint1: NSPoint(x: x(p.from), y: mid / 2), controlPoint2: NSPoint(x: x(p.to), y: mid / 2))
            path.stroke()
        }
        for p in row.bottom {
            color(p.to)
            let path = NSBezierPath()
            path.lineWidth = 2
            path.move(to: NSPoint(x: x(p.from), y: mid))
            path.curve(to: NSPoint(x: x(p.to), y: h), controlPoint1: NSPoint(x: x(p.from), y: mid * 1.5), controlPoint2: NSPoint(x: x(p.to), y: mid * 1.5))
            path.stroke()
        }
        laneColors[row.lane % laneColors.count].setFill()
        NSBezierPath(ovalIn: NSRect(x: x(row.lane) - 4, y: mid - 4, width: 8, height: 8)).fill()
    }
}

/// A small rounded label for a branch or tag.
private func refPill(_ text: String, kind: String) -> NSView {
    let l = label(text, size: 10, weight: kind == "head" ? .bold : .regular)
    let box = NSView()
    box.wantsLayer = true
    box.layer?.cornerRadius = 5
    switch kind {
    case "head": box.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.3).cgColor
    case "tag": box.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.3).cgColor
    default: box.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
    }
    fill(box, with: l, insets: NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5))
    l.setContentCompressionResistancePriority(.required, for: .horizontal)
    return box
}

final class GitPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    private weak var window: MainWindow?
    /// the project folder, and the repository's top folder once known
    private var dir: String?
    private var top: String?
    private let noneView = NSView()
    private let note = label("", size: 13, color: .secondaryLabelColor, wraps: true)
    private var initButton: NSButton!
    private let repoView = NSSplitView()
    private var branchButton: NSButton!
    private var refreshButton: NSButton!
    private var fetchButton: NSButton!
    private var pullButton: NSButton!
    private var pushButton: NSButton!
    private var commitButton: NSButton!
    private let message = NSTextView()
    private let status = label("", size: 11, color: .secondaryLabelColor, wraps: true, selectable: true)
    private let changesTable = NSTableView()
    private let changesEmpty = dimLabel("No changes", size: 12)
    private let logTable = NSTableView()
    private var commits: [(Git.Commit, Git.Row)] = []
    private var state = Git.Status()
    /// counts refreshes, so a slow one can't overwrite a newer one
    private var generation = 0
    /// Preferences → Git
    private var enabled = true
    private var soon = false
    private var busy = false
    private var diffWindows: [DiffWindow] = []

    init(window: MainWindow) {
        self.window = window
        super.init()
        build()
    }

    private func build() {
        // outside a repository
        note.alignment = .center
        note.preferredMaxLayoutWidth = 360
        initButton = button("Create Repository") { [weak self] in self?.createRepository() }
        let none = vstack([note, initButton], spacing: 12, align: .centerX)
        none.translatesAutoresizingMaskIntoConstraints = false
        noneView.addSubview(none)
        NSLayoutConstraint.activate([
            none.centerXAnchor.constraint(equalTo: noneView.centerXAnchor),
            none.centerYAnchor.constraint(equalTo: noneView.centerYAnchor),
            none.widthAnchor.constraint(lessThanOrEqualTo: noneView.widthAnchor, constant: -32),
        ])

        // the left column
        branchButton = NSButton(title: "", target: nil, action: nil)
        branchButton.bezelStyle = .texturedRounded
        branchButton.isBordered = false
        branchButton.font = .systemFont(ofSize: 13, weight: .semibold)
        branchButton.image = symbol("chevron.down", size: 9)
        branchButton.imagePosition = .imageTrailing
        branchButton.alignment = .left
        branchButton.lineBreakMode = .byTruncatingTail
        branchButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branchButton.onAction { [weak self] in self?.showBranches() }
        refreshButton = iconButton("arrow.clockwise", "Refresh") { [weak self] in
            self?.showStatus("", error: false)
            self?.refresh()
        }
        let head = hstack([branchButton, spacer(), refreshButton], spacing: 6)
        fetchButton = button("Fetch") { [weak self] in self?.fetch() }
        fetchButton.toolTip = "Fetch from all remotes"
        pullButton = button("Pull") { [weak self] in self?.pull() }
        pullButton.toolTip = "Bring this branch’s upstream into it"
        pushButton = button("Push") { [weak self] in self?.push() }
        pushButton.toolTip = "Push this branch to its remote"
        let remote = hstack([fetchButton, pullButton, pushButton], spacing: 4)
        remote.distribution = .fillEqually

        message.isRichText = false
        message.font = .systemFont(ofSize: 13)
        message.textContainerInset = NSSize(width: 4, height: 6)
        message.isVerticallyResizable = true
        message.autoresizingMask = [.width]
        message.textContainer?.widthTracksTextView = true
        message.allowsUndo = true
        message.setAccessibilityLabel("Commit message")
        let msgScroll = scroller(message)
        msgScroll.borderType = .bezelBorder
        msgScroll.heightAnchor.constraint(equalToConstant: 64).isActive = true
        commitButton = button("Commit") { [weak self] in self?.commit() }
        commitButton.bezelColor = .controlAccentColor
        commitButton.keyEquivalent = ""
        status.isHidden = true

        let ccol = NSTableColumn(identifier: .init("change"))
        changesTable.addTableColumn(ccol)
        changesTable.headerView = nil
        changesTable.rowHeight = 22
        changesTable.style = .sourceList
        changesTable.dataSource = self
        changesTable.delegate = self
        changesTable.target = self
        changesTable.action = #selector(changeClicked)
        let changesScroll = scroller(changesTable)
        changesEmpty.alignment = .center

        let msgLabel = label("Message", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let left = NSStackView(views: [head, remote, msgLabel, msgScroll, commitButton, status, changesScroll])
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 6
        left.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        for v in [head, remote, msgScroll, commitButton!, status, changesScroll] as [NSView] {
            v.widthAnchor.constraint(equalTo: left.widthAnchor, constant: -16).isActive = true
        }
        changesScroll.setContentHuggingPriority(.init(1), for: .vertical)
        changesScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        changesEmpty.translatesAutoresizingMaskIntoConstraints = false
        changesScroll.addSubview(changesEmpty)
        NSLayoutConstraint.activate([
            changesEmpty.centerXAnchor.constraint(equalTo: changesScroll.centerXAnchor),
            changesEmpty.topAnchor.constraint(equalTo: changesScroll.topAnchor, constant: 12),
        ])
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        // the history
        for (id, title, width) in [("graph", "", 30.0), ("subject", "Subject", 360.0), ("author", "Author", 130.0),
                                   ("date", "Date", 150.0), ("hash", "Commit", 64.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            c.resizingMask = id == "subject" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            logTable.addTableColumn(c)
        }
        logTable.rowHeight = rowHeight
        logTable.intercellSpacing = NSSize(width: 6, height: 0)
        logTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        logTable.dataSource = self
        logTable.delegate = self
        logTable.target = self
        logTable.action = #selector(commitClicked)
        logTable.usesAlternatingRowBackgroundColors = false
        let logScroll = scroller(logTable, horizontal: true)

        repoView.isVertical = true
        repoView.dividerStyle = .thin
        repoView.addArrangedSubview(left)
        repoView.addArrangedSubview(logScroll)
        repoView.setHoldingPriority(.init(260), forSubviewAt: 0)

        fill(view, with: noneView)
        fill(view, with: repoView)
        DispatchQueue.main.async { self.repoView.setPosition(320, ofDividerAt: 0) }
        showNone("Open a project folder to use Git.", canInit: false)
    }

    private var controls: [NSControl] { [branchButton, refreshButton, fetchButton, pullButton, pushButton, commitButton, initButton] }

    private var mapped: Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }

    // MARK: public API

    /// Show the repository holding `dir` (the project folder).
    func setDir(_ dir: String?) {
        self.dir = dir
        top = nil
        showStatus("", error: false)
        refresh()
    }

    /// Turn Git on or off (Preferences): off, nothing runs git and nothing shows its state.
    func setEnabled(_ on: Bool) {
        enabled = on
        if on {
            refresh()
        } else {
            generation += 1 // drop refreshes under way
            commits = []
            logTable.reloadData()
            setRepo(nil, Git.Status())
        }
    }

    func fetch() {
        guard let top else { return }
        run("Fetching…") {
            _ = try Git.run(top, ["fetch", "--all", "--prune"]).get()
            return "Fetched."
        }
    }

    /// The branch, with commits to push (↑) and pull (↓); nil outside a repository.
    func summary() -> String? {
        top == nil ? nil : state.summary
    }

    /// Severities for the sidebar, by path relative to the project folder.
    func fileClasses() -> [String: Git.Severity] {
        guard let top, let dir else { return [:] }
        // git names files from the repository's real path; the tree, from the folder as opened
        let real = realPath(dir)
        let prefix: String
        if real == top { prefix = "" } else if real.hasPrefix(top + "/") { prefix = String(real.dropFirst(top.count + 1)) } else { return [:] }
        return Git.treeClasses(state.changes, prefix: prefix)
    }

    /// Give `page` the text its file has at HEAD, for its change bars;
    /// none when Git is off or the file isn't in HEAD.
    func loadBase(_ page: EditorPage) {
        guard enabled, let top else {
            page.setGitBase(nil)
            return
        }
        let path = realPath(page.path)
        guard path.hasPrefix(top + "/") else {
            page.setGitBase(nil)
            return
        }
        let rel = String(path.dropFirst(top.count + 1))
        DispatchQueue.global(qos: .utility).async { [weak page] in
            let base = try? Git.run(top, ["show", "HEAD:\(rel)"]).get()
            DispatchQueue.main.async { page?.setGitBase(base) }
        }
    }

    /// Refresh once a burst of file changes (a save, a checkout) settles.
    func refreshSoon() {
        if soon { return }
        soon = true
        after(0.3) { [weak self] in
            self?.soon = false
            self?.refresh()
        }
    }

    /// Re-read the repository: its status always, the graph when it shows.
    func refresh() {
        guard enabled else { return }
        guard let dir else { return showNone("Open a project folder to use Git.", canInit: false) }
        guard Git.executable != nil else { return showNone("Git isn’t installed.", canInit: false) }
        generation += 1
        let gen = generation
        let wantLog = mapped
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let top = Git.toplevel(dir) else {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.showNone("This project isn’t in a Git repository.", canInit: true)
                }
                return
            }
            let status = Git.run(top, ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"]).map(Git.parseStatus)
            var log: String?
            switch status {
            case let .success(s) where s.unborn: log = ""
            case .success where wantLog: log = (try? Git.run(top, ["log", "--all", "--topo-order", "-n", Git.logLimit, Git.logFormat]).get()) ?? ""
            default: break
            }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.noneView.isHidden = true
                self.repoView.isHidden = false
                switch status {
                case let .success(s):
                    self.showChanges(s)
                    self.setRepo(top, s)
                    self.branchButton.title = self.summary() ?? ""
                case let .failure(e):
                    self.showStatus(e.message, error: true)
                }
                if let log { self.showLog(Git.parseLog(log)) }
            }
        }
    }

    // MARK: operations

    private func showStatus(_ text: String, error: Bool) {
        // git's errors run long and would stretch the panel: the first lines here, all in the tooltip
        let lines = text.components(separatedBy: "\n")
        let short = lines.count > 3 ? lines[..<3].joined(separator: "\n") + "\n…" : text
        status.stringValue = short
        status.toolTip = short != text ? text : nil
        status.isHidden = text.isEmpty
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }

    /// Pull and switch rewrite files: not under tabs with unsaved changes,
    /// whose saving would undo them.
    private func unsaved() -> Bool {
        let u = window?.hasUnsaved ?? false
        if u { showStatus("Save or close the files with unsaved changes first.", error: true) }
        return u
    }

    /// Run a git operation with the controls off, then show how it went.
    private func run(_ busyText: String, _ op: @escaping () throws -> String) {
        for c in controls { c.isEnabled = false }
        changesTable.isEnabled = false
        busy = true
        showStatus(busyText, error: false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error> = Result { try op() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                for c in self.controls { c.isEnabled = true }
                self.changesTable.isEnabled = true
                let text: String
                switch result {
                case let .success(t): text = t
                case let .failure(e as Git.GitError): text = e.message
                case let .failure(e): text = "\(e)"
                }
                if case .failure = result { self.showStatus(text, error: true) } else { self.showStatus(text, error: false) }
                // started from the status bar, with the panel closed
                if !self.mapped, let first = text.components(separatedBy: "\n").first, !first.isEmpty { self.window?.toast(first) }
                // pull and switch change files: reload the tabs showing them
                self.window?.checkDiskChanges()
                self.refresh()
            }
        }
    }

    private func pull() {
        guard let top, !unsaved() else { return }
        run("Pulling…") {
            // git won't choose between merging and rebasing diverged branches unless told:
            // merge, its old default, unless the user picked
            let picked = (try? Git.run(top, ["config", "--get", "pull.rebase"]).get()) != nil
            _ = try Git.run(top, picked ? ["pull", "--no-edit"] : ["pull", "--no-edit", "--no-rebase"]).get()
            return "Pulled."
        }
    }

    private func push() {
        guard let top else { return }
        let upstream = state.upstream
        run("Pushing…") {
            if let u = upstream {
                _ = try Git.run(top, ["push"]).get()
                return "Pushed to \(u)."
            }
            let remotes = try Git.run(top, ["remote"]).get().components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let remote = remotes.first(where: { $0 == "origin" }) ?? remotes.first else {
                throw Git.GitError(message: "This repository has no remote to push to.")
            }
            _ = try Git.run(top, ["push", "--set-upstream", remote, "HEAD"]).get()
            return "Pushed to \(remote)."
        }
    }

    private func commit() {
        guard let top else { return }
        let msg = message.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.isEmpty {
            showStatus("Write a commit message first.", error: true)
            view.window?.makeFirstResponder(message)
            return
        }
        // nothing staged: commit everything, as the button says
        let all = !state.changes.contains { $0.staged }
        run("Committing…") { [weak self] in
            if all { _ = try Git.run(top, ["add", "-A"]).get() }
            _ = try Git.run(top, ["commit", "-q", "-m", msg]).get()
            DispatchQueue.main.async { self?.message.string = "" }
            return "Committed."
        }
    }

    private func createRepository() {
        guard let dir else { return }
        run("Creating the repository…") {
            _ = try Git.run(dir, ["init", "-q"]).get()
            return ""
        }
    }

    private func toggleStage(_ c: Git.Change) {
        guard let top else { return }
        let unborn = state.unborn
        run("") {
            let args: [String]
            switch (c.staged, unborn) {
            case (false, _): args = ["add", "-A", "--", c.path]
            case (true, false): args = ["restore", "--staged", "--", c.path]
            case (true, true): args = ["rm", "-q", "-r", "--cached", "--", c.path]
            }
            _ = try Git.run(top, args).get()
            return ""
        }
    }

    private func showNone(_ text: String, canInit: Bool) {
        note.stringValue = text
        initButton.isHidden = !canInit
        noneView.isHidden = false
        repoView.isHidden = true
        setRepo(nil, Git.Status())
    }

    /// Keep the repository's state and tell the window, which colours the
    /// sidebar and, when HEAD moved, reloads the editors' change bars.
    private func setRepo(_ top: String?, _ s: Git.Status) {
        let moved = self.top != top || state.oid != s.oid
        self.top = top
        state = s
        window?.gitStatusChanged(headMoved: moved)
    }

    private func showChanges(_ s: Git.Status) {
        if s.unborn {
            branchButton.toolTip = "No commits yet"
        } else if let u = s.upstream {
            branchButton.toolTip = "Tracking \(u): \(s.ahead) to push, \(s.behind) to pull. Click to switch branches"
        } else {
            branchButton.toolTip = "No upstream branch: Push sets one. Click to switch branches"
        }
        pushButton.isEnabled = !s.unborn // nothing to push yet
        pullButton.isEnabled = s.upstream != nil
        let staged = s.changes.contains { $0.staged }
        commitButton.title = staged || s.changes.isEmpty ? "Commit" : "Commit All"
        commitButton.toolTip = staged ? "Commit the staged changes" : "Stage every change and commit"
        commitButton.isEnabled = !s.changes.isEmpty
        changesShown = s.changes
        changesTable.reloadData()
        changesEmpty.isHidden = !s.changes.isEmpty
    }

    private var changesShown: [Git.Change] = []

    private func showLog(_ list: [Git.Commit]) {
        let rows = Git.layout(list)
        // very wide graphs are clipped at 16 lanes
        let lanes = min(rows.map(\.width).max() ?? 1, 16)
        logTable.tableColumns.first?.width = max(CGFloat(lanes) * lane, lane)
        commits = Array(zip(list, rows))
        logTable.reloadData()
    }

    private func showBranches() {
        guard let top else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let out = (try? Git.run(top, ["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes"]).get()) ?? ""
            DispatchQueue.main.async { self?.popBranchMenu(Git.parseBranches(out)) }
        }
    }

    private func popBranchMenu(_ refs: [String]) {
        let menu = NSMenu()
        let current = "refs/heads/\(state.branch)"
        for r in refs {
            let local = r.hasPrefix("refs/heads/") ? String(r.dropFirst("refs/heads/".count)) : nil
            let name = local ?? String(r.dropFirst("refs/remotes/".count))
            let item = NSMenuItem(name) { [weak self] in self?.switchTo(r) }
            item.state = r == current ? .on : .off
            if local == nil {
                item.attributedTitle = NSAttributedString(string: name, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                                       .font: NSFont.menuFont(ofSize: 0)])
                item.toolTip = "Remote branch: switching makes a local branch that tracks it"
            }
            menu.addItem(item)
        }
        if !refs.isEmpty { menu.addItem(.separator()) }
        menu.addItem(NSMenuItem("New Branch from Here…") { [weak self] in self?.newBranch() })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: branchButton.isFlipped ? branchButton.bounds.height + 4 : -4), in: branchButton)
    }

    private func switchTo(_ r: String) {
        guard let top, r != "refs/heads/\(state.branch)", !unsaved() else { return }
        run("Switching…") {
            if r.hasPrefix("refs/heads/") {
                let b = String(r.dropFirst("refs/heads/".count))
                _ = try Git.run(top, ["switch", b]).get()
                return "Switched to \(b)."
            }
            // a remote branch: switch to a new local one tracking it
            let rb = String(r.dropFirst("refs/remotes/".count))
            _ = try Git.run(top, ["switch", "--track", rb]).get()
            let name = rb.split(separator: "/", maxSplits: 1).last.map(String.init) ?? rb
            return "Switched to \(name)."
        }
    }

    private func newBranch() {
        guard let top else { return }
        askText(view.window, title: "New Branch", message: "A new branch from here; the files stay as they are.", ok: "Create") { [weak self] name in
            // from HEAD, so the files stay as they are
            self?.run("Creating the branch…") {
                _ = try Git.run(top, ["switch", "-c", name]).get()
                return "Switched to the new branch \(name)."
            }
        }
    }

    // MARK: diffs

    @objc private func changeClicked() {
        let row = changesTable.clickedRow
        guard row >= 0, row < changesShown.count else { return }
        showFileDiff(changesShown[row])
    }

    @objc private func commitClicked() {
        let row = logTable.clickedRow
        guard row >= 0, row < commits.count else { return }
        showCommit(commits[row].0)
    }

    /// The file at HEAD (nothing when it's new) against the file on disk (nothing when deleted).
    func showFileDiff(_ c: Git.Change) {
        guard let top else { return }
        let rel = c.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let old = (try? Git.run(top, ["show", "HEAD:\(rel)"]).get()) ?? ""
            let path = Paths.join(top, rel)
            let new = (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let f = Git.fileDiff(path: rel, old: old, new: new, state: c.state)
            DispatchQueue.main.async {
                self?.present(title: rel, info: nil, files: [f], open: Paths.isFile(path) ? path : nil)
            }
        }
    }

    func showCommit(_ c: Git.Commit) {
        guard let top else { return }
        let when = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(c.time)), dateStyle: .full, timeStyle: .medium)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let body = ((try? Git.run(top, ["show", "-s", "--format=%b", c.hash]).get()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // a merge shows what it brought in: its changes against the first parent
            let diff = Git.run(top, ["show", "--format=", "--patch", "-M", "--no-color", "--no-ext-diff", "--no-textconv",
                                     "--diff-merges=first-parent", c.hash])
            let files: [Git.FileDiff], summary: String
            switch diff {
            case let .success(d):
                files = Git.parseDiff(d)
                let a = files.reduce(0) { $0 + $1.added }, r = files.reduce(0) { $0 + $1.removed }
                summary = files.isEmpty ? "No files changed" : "\(files.count) file\(files.count == 1 ? "" : "s") changed, +\(a) −\(r)"
            case let .failure(e):
                files = []
                summary = e.message
            }
            let info = NSMutableAttributedString(string: c.subject, attributes: [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
            if !body.isEmpty {
                info.append(NSAttributedString(string: "\n\n" + body, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
            }
            let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
            info.append(NSAttributedString(string: "\n\n\(c.author) <\(c.email)> · \(when) · \(c.hash)\n\(summary)", attributes: small))
            DispatchQueue.main.async {
                self?.present(title: c.subject, info: info, files: files, open: nil)
            }
        }
    }

    private func present(title: String, info: NSAttributedString?, files: [Git.FileDiff], open: String?) {
        let w = DiffWindow(title: title, info: info, files: files, open: open, owner: window)
        diffWindows.append(w)
        w.onClose = { [weak self, weak w] in self?.diffWindows.removeAll { $0 === w } }
        if let parent = view.window, let win = w.window {
            let f = parent.frame
            win.setFrameOrigin(NSPoint(x: f.midX - win.frame.width / 2, y: f.midY - win.frame.height / 2))
        }
        w.showWindow(nil)
    }

    var openDiffWindows: [NSWindow] { diffWindows.compactMap(\.window) }

    // MARK: tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === changesTable ? changesShown.count : commits.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === changesTable { return changeCell(changesShown[row]) }
        let (c, r) = commits[row]
        switch tableColumn?.identifier.rawValue {
        case "graph":
            let g = GraphCell()
            g.row = r
            return g
        case "subject":
            var views: [NSView] = []
            for ref in c.refs {
                if ref.hasPrefix("HEAD -> ") {
                    views.append(refPill(String(ref.dropFirst(8)), kind: "head"))
                } else if ref == "HEAD" {
                    views.append(refPill("HEAD", kind: "head"))
                } else if ref.hasPrefix("tag: ") {
                    views.append(refPill(String(ref.dropFirst(5)), kind: "tag"))
                } else if !ref.hasSuffix("/HEAD") {
                    views.append(refPill(ref, kind: ""))
                }
            }
            views.append(label(c.subject, size: 12))
            let s = hstack(views, spacing: 4)
            s.toolTip = "\(c.subject)\n\(c.author) <\(c.email)>\n\(c.hash)\nClick for the changes"
            return s
        case "author": return centered(dimLabel(c.author, size: 12))
        case "date": return centered(dimLabel(Git.date(c.time), size: 12))
        default:
            let l = dimLabel(String(c.hash.prefix(7)), size: 11)
            l.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            return centered(l)
        }
    }

    private func centered(_ v: NSView) -> NSView {
        hstack([v], spacing: 0)
    }

    private func changeCell(_ c: Git.Change) -> NSView {
        let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        check.allowsMixedState = true
        check.state = c.staged ? (c.worktree != "." ? .mixed : .on) : .off
        check.toolTip = c.staged ? "Staged: click to unstage" : "Click to stage"
        check.onAction { [weak self] in self?.toggleStage(c) }
        let state = c.state
        let letterText: String
        switch state {
        case "?": letterText = "U"
        case "U": letterText = "!"
        default: letterText = String(state)
        }
        let letter = label(letterText, size: 12)
        letter.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        letter.textColor = severityColor(Git.severity(state))
        switch state {
        case "?": letter.toolTip = "Untracked"
        case "A": letter.toolTip = "Added"
        case "D": letter.toolTip = "Deleted"
        case "R": letter.toolTip = "Renamed"
        case "C": letter.toolTip = "Copied"
        case "U": letter.toolTip = "Conflict"
        default: letter.toolTip = "Modified"
        }
        let name = label(c.path, size: 12)
        name.lineBreakMode = .byTruncatingHead
        name.toolTip = "\(c.path)\nClick for the changes"
        return hstack([check, letter, name], spacing: 8)
    }

    // for the smoke test
    var isRepo: Bool { top != nil }
    var changeCount: Int { changesShown.count }
    var commitCount: Int { commits.count }
    var statusText: String { status.stringValue }
    var isBusy: Bool { busy }
    func setMessageForTest(_ text: String) { message.string = text }
    func commitForTest() { commit() }
}

// MARK: - The diff viewer

private enum DiffItem {
    case info(NSAttributedString)
    case file(Int)
    case line(Int, Int)
}

private final class DiffRowView: NSTableRowView {
    var color: NSColor?
    override func drawBackground(in dirtyRect: NSRect) {
        if let color {
            color.setFill()
            bounds.fill()
        }
    }
}

final class DiffWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let files: [Git.FileDiff]
    private let info: NSAttributedString?
    private var collapsed = Set<Int>()
    private var items: [DiffItem] = []
    private let table = NSTableView()
    private let digits: Int
    private var foldButton: NSButton?
    var onClose: () -> Void = {}

    init(title: String, info: NSAttributedString?, files: [Git.FileDiff], open: String?, owner: MainWindow?) {
        self.files = files
        self.info = info
        let maxLine = files.flatMap(\.lines).compactMap { max($0.old ?? 0, $0.new ?? 0) }.max() ?? 0
        digits = max(String(maxLine).count, 3)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self

        let col = NSTableColumn(identifier: .init("diff"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.usesAutomaticRowHeights = true
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        let sv = scroller(table)

        var bar: [NSView] = []
        if let open, let owner {
            bar.append(button("Open File") { [weak self, weak owner] in
                self?.close()
                _ = owner?.openFile(open)
            })
        }
        bar.append(spacer())
        if files.count > 1 {
            let fold = button("Collapse All") { [weak self] in self?.toggleAll() }
            foldButton = fold
            bar.append(fold)
        }
        let top = hstack(bar, spacing: 8)
        top.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        let content = NSView()
        for v in [top, sv] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            sv.topAnchor.constraint(equalTo: top.bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        w.contentView = content
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { onClose() }

    override func cancelOperation(_ sender: Any?) { close() }

    private func rebuild() {
        items = []
        if let info { items.append(.info(info)) }
        for (i, f) in files.enumerated() {
            items.append(.file(i))
            if !collapsed.contains(i) {
                for j in f.lines.indices { items.append(.line(i, j)) }
            }
        }
        table.reloadData()
    }

    private func toggleAll() {
        let expand = foldButton?.title == "Expand All"
        collapsed = expand ? [] : Set(files.indices)
        foldButton?.title = expand ? "Collapse All" : "Expand All"
        rebuild()
    }

    @objc private func clicked() {
        let row = table.clickedRow
        guard row >= 0, row < items.count, case let .file(i) = items[row] else { return }
        // a click on a file's header folds it
        if collapsed.contains(i) { collapsed.remove(i) } else { collapsed.insert(i) }
        rebuild()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = DiffRowView()
        switch items[row] {
        case .file: v.color = NSColor.labelColor.withAlphaComponent(0.06)
        case let .line(i, j):
            switch files[i].lines[j].kind {
            case .added: v.color = NSColor.systemGreen.withAlphaComponent(0.15)
            case .removed: v.color = NSColor.systemRed.withAlphaComponent(0.15)
            case .hunk: v.color = NSColor.controlAccentColor.withAlphaComponent(0.1)
            default: v.color = nil
            }
        case .info: v.color = nil
        }
        return v
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        switch items[row] {
        case let .info(text):
            let l = NSTextField(labelWithAttributedString: text)
            l.isSelectable = true
            l.lineBreakMode = .byWordWrapping
            l.maximumNumberOfLines = 0
            l.preferredMaxLayoutWidth = 900
            let v = NSView()
            fill(v, with: l, insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
            return v
        case let .file(i):
            let f = files[i]
            let chevron = NSImageView(image: symbol(collapsed.contains(i) ? "chevron.right" : "chevron.down", size: 10) ?? NSImage())
            let st = label(String(f.status), size: 12)
            st.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
            st.textColor = severityColor(Git.severity(f.status))
            let name = label(f.from.map { "\($0) → \(f.path)" } ?? f.path, size: 13, weight: .semibold)
            name.lineBreakMode = .byTruncatingHead
            let add = label("+\(f.added)", size: 12, color: .systemGreen)
            let del = label("−\(f.removed)", size: 12, color: .systemRed)
            let s = hstack([chevron, st, name, spacer(), add, del], spacing: 8)
            s.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 12)
            return s
        case let .line(i, j):
            let d = files[i].lines[j]
            if d.kind == .note {
                let l = label(d.text, size: 12, color: .secondaryLabelColor)
                l.font = NSFontManager.shared.convert(.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
                let s = hstack([l], spacing: 0)
                s.edgeInsets = NSEdgeInsets(top: 6, left: 16, bottom: 6, right: 8)
                return s
            }
            let numWidth = CGFloat(digits) * 7.5 + 12
            func num(_ n: Int?) -> NSTextField {
                let l = label(n.map(String.init) ?? "", size: 12, color: .tertiaryLabelColor)
                l.font = mono
                l.alignment = .right
                l.widthAnchor.constraint(equalToConstant: numWidth).isActive = true
                return l
            }
            let sign = label(d.kind == .added ? "+" : d.kind == .removed ? "−" : "", size: 12, color: .tertiaryLabelColor)
            sign.font = mono
            sign.widthAnchor.constraint(equalToConstant: 12).isActive = true
            let text = NSMutableAttributedString(string: d.text, attributes: [
                .font: mono, .foregroundColor: d.kind == .hunk ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ])
            let wordColor = d.kind == .added ? NSColor.systemGreen.withAlphaComponent(0.35) : NSColor.systemRed.withAlphaComponent(0.35)
            for r in d.words where NSMaxRange(r) <= text.length { text.addAttribute(.backgroundColor, value: wordColor, range: r) }
            let body = NSTextField(labelWithAttributedString: text)
            body.lineBreakMode = .byCharWrapping
            body.maximumNumberOfLines = 0
            body.isSelectable = true
            body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let s = hstack([num(d.old), num(d.new), sign, body], spacing: 0, align: .top)
            s.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
            return s
        }
    }
}
