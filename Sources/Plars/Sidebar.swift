import AppKit
import CoreServices
import PlarsKit
import PlarsCore

// MARK: - file tree

/// The project folder: click a file to open it; context menu for new,
/// rename, trash, cut/copy/paste, reveal, set as main; drag to move, drop
/// from Finder to copy. Changed files are coloured as Git sees them.
final class FileTreeView: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    final class Node {
        let path: String
        let isDir: Bool
        var children: [Node]?
        init(path: String, isDir: Bool) { self.path = path; self.isDir = isDir }
        var name: String { Paths.basename(path) }
    }

    unowned let window: MainWindow
    let view = NSView()
    let outline = NSOutlineView()
    private var root: Node?
    private var cache: [String: Node] = [:]
    private var expanded: Set<String> = []
    private var gitClasses: [String: Git.Severity] = [:]
    var mainFile: String? { didSet { outline.reloadData(); restoreExpansion() } }
    private var stream: FSEventStreamRef?
    private let refreshTimer = Debouncer(0.3)
    private let empty = StatusPage(icon: "folder", title: "No Folder Open", detail: "Open a project folder to see its files.")
    private var restoring = false

    init(window: MainWindow) {
        self.window = window
        super.init()
        let col = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.indentationPerLevel = 12
        outline.autoresizesOutlineColumn = true
        outline.target = self
        outline.action = #selector(clicked)
        outline.doubleAction = #selector(doubleClicked)
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.setDraggingSourceOperationMask([.copy], forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let sv = scroller(outline)
        sv.drawsBackground = false
        fill(view, with: sv)
        fill(view, with: empty)
    }

    deinit { stopWatching() }

    func setRoot(_ path: String) {
        cache.removeAll()
        expanded.removeAll()
        let r = Node(path: path, isDir: true)
        root = r
        load(r)
        empty.isHidden = true
        outline.reloadData()
        watch(path)
    }

    private func load(_ n: Node) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: n.path)) ?? []
        var out: [Node] = []
        for name in names where !name.hasPrefix(".") {
            let p = Paths.join(n.path, name)
            let dir = Paths.isDirectory(p)
            let node: Node
            if let c = cache[p], c.isDir == dir { node = c } else { node = Node(path: p, isDir: dir); cache[p] = node }
            out.append(node)
        }
        out.sort { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        n.children = out
    }

    /// Rescan the folders that are loaded, keeping what is expanded.
    func refresh() {
        guard let root else { return }
        func walk(_ n: Node) {
            guard n.isDir, n.children != nil else { return }
            load(n)
            for c in n.children ?? [] where c.isDir && expanded.contains(c.path) { walk(c) }
        }
        walk(root)
        let selected = (outline.item(atRow: outline.selectedRow) as? Node)?.path
        outline.reloadData()
        restoreExpansion()
        if let selected, let n = cache[selected] {
            let r = outline.row(forItem: n)
            if r >= 0 { outline.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false) }
        }
    }

    private func restoreExpansion() {
        restoring = true
        for p in expanded.sorted(by: { $0.count < $1.count }) {
            if let n = cache[p] { outline.expandItem(n) }
        }
        restoring = false
    }

    func setGitClasses(_ c: [String: Git.Severity]) {
        gitClasses = c
        outline.reloadData()
        restoreExpansion()
    }

    /// Select `path` in the tree, expanding the folders above it.
    func reveal(_ path: String?) {
        guard let path, let root, Paths.isInside(path, root.path) else {
            outline.deselectAll(nil)
            return
        }
        let rel = String(path.dropFirst(root.path.count + 1))
        var cur = root
        var acc = root.path
        let parts = rel.split(separator: "/").map(String.init)
        for (i, part) in parts.enumerated() {
            acc = Paths.join(acc, part)
            if cur.children == nil { load(cur) }
            guard let next = cur.children?.first(where: { $0.path == acc }) else {
                refresh()
                guard let again = cache[acc] else { return }
                cur = again
                continue
            }
            if i < parts.count - 1 {
                if next.children == nil { load(next) }
                expanded.insert(next.path)
                outline.reloadItem(cur === root ? nil : cur, reloadChildren: true)
                outline.expandItem(next)
            }
            cur = next
        }
        let r = outline.row(forItem: cur)
        if r >= 0 {
            outline.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
            outline.scrollRowToVisible(r)
        }
    }

    // MARK: watching

    private func watch(_ path: String) {
        stopWatching()
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let me = Unmanaged<FileTreeView>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { me.changedOnDisk() }
        }
        guard let s = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
        stream = s
    }

    private func stopWatching() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
    }

    private func changedOnDisk() {
        refreshTimer.schedule { [weak self] in
            self?.refresh()
            self?.window.filesChanged()
        }
    }

    // MARK: data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = (item as? Node) ?? root else { return 0 }
        if n.children == nil { load(n) }
        return n.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let n = (item as? Node) ?? root!
        return n.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.isDir ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node, let root else { return nil }
        let cell = NSTableCellView()
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: n.path))
        icon.imageScaling = .scaleProportionallyDown
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let text = NSTextField(labelWithString: n.name)
        text.lineBreakMode = .byTruncatingMiddle
        let rel = String(n.path.dropFirst(root.path.count + 1))
        if let sev = gitClasses[rel] {
            switch sev {
            case .success: text.textColor = .systemGreen
            case .warning: text.textColor = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemYellow : .systemOrange }
            case .error: text.textColor = .systemRed
            }
        }
        var views: [NSView] = [icon, text]
        if n.path == mainFile {
            let star = NSImageView(image: symbol("star.fill", "Main file", size: 9) ?? NSImage())
            star.contentTintColor = .systemYellow
            star.toolTip = "Main file (preview & debug)"
            views.append(star)
        }
        let row = hstack(views, spacing: 5)
        cell.textField = text
        cell.imageView = icon
        fill(cell, with: row)
        cell.toolTip = Paths.tilde(n.path)
        return cell
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if let n = notification.userInfo?["NSObject"] as? Node { expanded.insert(n.path) }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if !restoring, let n = notification.userInfo?["NSObject"] as? Node { expanded.remove(n.path) }
    }

    @objc private func clicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? Node else { return }
        if n.isDir {
            if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
        } else {
            window.openFile(n.path)
        }
    }

    @objc private func doubleClicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? Node, !n.isDir else { return }
        if window.findPage(n.path) == nil, !Paths.isTypst(n.path) {
            window.treeAction("open-external", path: n.path)
        }
    }

    // MARK: context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let root else { return }
        let n = outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? Node : nil
        let path = n?.path ?? root.path
        let isDir = n?.isDir ?? true
        let target = isDir ? path : Paths.parent(path)
        func add(_ title: String, _ action: String, _ p: String) {
            let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [action, p]
            menu.addItem(item)
        }
        add("New File…", "new-file", target)
        add("New Folder…", "new-folder", target)
        add("Paste", "paste", target)
        if path != root.path {
            menu.addItem(.separator())
            if Paths.isTypst(path) { add("Set as Main File (Preview & Debug)", "set-main", path) }
            add("Cut", "cut", path)
            add("Copy", "copy", path)
            add("Rename…", "rename", path)
            add("Move to Trash", "trash", path)
        }
        menu.addItem(.separator())
        if !isDir { add("Open with Default App", "open-external", path) }
        add("Copy Path", "copy-path", path)
        add("Show in Finder", "reveal", path)
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let a = sender.representedObject as? [String], a.count == 2 else { return }
        window.treeAction(a[0], path: a[1])
    }

    // MARK: drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let n = item as? Node else { return nil }
        return URL(fileURLWithPath: n.path) as NSURL
    }

    private func dropDir(_ item: Any?) -> String? {
        if let n = item as? Node { return n.isDir ? n.path : Paths.parent(n.path) }
        return root?.path
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let dir = dropDir(item) else { return [] }
        if let n = item as? Node, !n.isDir, let parent = cache[Paths.parent(n.path)] {
            outlineView.setDropItem(parent.path == root?.path ? nil : parent, dropChildIndex: NSOutlineViewDropOnItemIndex)
        } else {
            outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        }
        let local = (info.draggingSource as? NSOutlineView) === outline
        _ = dir
        return local && !NSEvent.modifierFlags.contains(.option) ? .move : .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let dir = dropDir(item),
              let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return false }
        let local = (info.draggingSource as? NSOutlineView) === outline
        window.transfer(urls.map(\.path), into: dir, move: local && !NSEvent.modifierFlags.contains(.option))
        return true
    }
}

// MARK: - outline

/// The headings (document symbols) of the current file.
final class OutlineView: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    private let table = NSTableView()
    private let empty = dimLabel("No headings in this file.", size: NSFont.systemFontSize)
    private(set) var items: [OutlineItem] = []
    private let onJump: (Int, Int) -> Void
    private var highlighting = false

    init(onJump: @escaping (Int, Int) -> Void) {
        self.onJump = onJump
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("h")))
        table.headerView = nil
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        let sv = scroller(table)
        sv.drawsBackground = false
        fill(view, with: sv)
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
        ])
    }

    func setSymbols(_ symbols: [JSON]) {
        let new = OutlineItem.flatten(symbols)
        empty.isHidden = !new.isEmpty
        guard new != items else { return }
        items = new
        table.reloadData()
    }

    /// Select the heading the caret is under.
    func highlight(line: Int) {
        guard let i = items.lastIndex(where: { $0.line <= line }) else {
            table.deselectAll(nil)
            return
        }
        highlighting = true
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        table.scrollRowToVisible(i)
        highlighting = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let it = items[row]
        let t = NSTextField(labelWithString: it.name)
        t.lineBreakMode = .byTruncatingTail
        t.font = it.depth == 0 ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
        let cell = NSTableCellView()
        cell.textField = t
        t.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(t)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4 + CGFloat(it.depth) * 14),
            t.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            t.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    @objc private func clicked() {
        let r = table.clickedRow
        guard r >= 0, r < items.count else { return }
        onJump(items[r].line, items[r].character)
    }
}

// MARK: - project search

/// Find (and replace) across the project's text files.
final class ProjectSearchView: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    unowned let window: MainWindow
    let view = NSView()
    let field = NSSearchField()
    private let replaceField = NSTextField()
    private var caseButton: NSButton!
    private var wordButton: NSButton!
    private var regexButton: NSButton!
    let summary = dimLabel("")
    private let table = NSTableView()
    private var rows: [Row] = []
    private var root: String?

    enum Row {
        case file(String)
        case hit(ProjectSearch.Hit)
    }

    init(window: MainWindow) {
        self.window = window
        super.init()
        field.placeholderString = "Search the project"
        field.delegate = self
        field.target = self
        field.action = #selector(run)
        field.sendsWholeSearchString = true
        replaceField.placeholderString = "Replace with"
        func toggle(_ t: String, _ tip: String) -> NSButton {
            let b = NSButton(title: t, target: nil, action: nil)
            b.setButtonType(.pushOnPushOff)
            b.bezelStyle = .recessed
            b.toolTip = tip
            b.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
            return b
        }
        caseButton = toggle("Aa", "Match case")
        wordButton = toggle("W", "Whole word")
        regexButton = toggle(".*", "Regular expression")
        let find = button("Find") { [weak self] in self?.run() }
        find.keyEquivalent = ""
        let replaceAll = button("Replace All") { [weak self] in self?.confirmReplace() }
        replaceAll.toolTip = "Replace all matches in the project"
        summary.lineBreakMode = .byWordWrapping
        summary.maximumNumberOfLines = 2
        table.addTableColumn(NSTableColumn(identifier: .init("r")))
        table.headerView = nil
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.usesAutomaticRowHeights = true
        let sv = scroller(table)
        sv.drawsBackground = false
        let opts = hstack([caseButton, wordButton, regexButton, find, replaceAll], spacing: 4)
        let col = NSStackView(views: [field, replaceField, opts, summary, sv])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6
        col.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 0, right: 6)
        for v in [field, replaceField, sv, summary] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -12).isActive = true
        }
        sv.setContentHuggingPriority(.defaultLow, for: .vertical)
        fill(view, with: col)
    }

    func setRoot(_ r: String) {
        root = r
        rows = []
        table.reloadData()
        summary.stringValue = ""
    }

    func focus(with text: String?) {
        if let text { field.stringValue = text }
        view.window?.makeFirstResponder(field)
        if text != nil { run() }
    }

    private func pattern() -> NSRegularExpression? {
        guard !field.stringValue.isEmpty else { return nil }
        do {
            return try ProjectSearch.pattern(field.stringValue, matchCase: caseButton.state == .on, wholeWord: wordButton.state == .on,
                                             regex: regexButton.state == .on)
        } catch {
            summary.stringValue = "Invalid pattern: \(error)"
            return nil
        }
    }

    private func read(_ path: String) -> String? {
        window.findPage(path)?.string ?? Files.readUTF8(path)
    }

    @objc func run() {
        rows = []
        table.reloadData()
        guard let re = pattern(), let root = root ?? window.projectRoot else { return }
        let open = Dictionary(window.pages.map { ($0.path, $0.string) }, uniquingKeysWith: { a, _ in a })
        summary.stringValue = "Searching…"
        background({
            // the walk too: a big project shouldn't freeze the window
            ProjectSearch.search(re, in: ProjectSearch.files(root: root)) { open[$0] ?? Files.readUTF8($0) }
        }, done: { [weak self] (result: ProjectSearch.Result) in
            guard let self else { return }
            for f in result.files {
                self.rows.append(.file(f.path))
                for h in f.hits { self.rows.append(.hit(h)) }
            }
            self.summary.stringValue = result.summary
            self.table.reloadData()
        })
    }

    private func confirmReplace() {
        guard let re = pattern() else { return }
        confirm(window.window, title: "Replace in Project?",
                message: "Replace every match of “\(field.stringValue)” with “\(replaceField.stringValue)” in all project files. Open files are changed in the editor (undoable); closed files are rewritten on disk.",
                ok: "Replace All", destructive: true) { [weak self] ok in
            if ok { self?.replaceAll(re) }
        }
    }

    private func replaceAll(_ re: NSRegularExpression) {
        guard let root = root ?? window.projectRoot else { return }
        var changed = 0
        for path in ProjectSearch.files(root: root) {
            guard let text = read(path) else { continue }
            let (new, n) = ProjectSearch.replace(text, re, with: replaceField.stringValue, regex: regexButton.state == .on)
            guard n > 0 else { continue }
            changed += n
            if let page = window.findPage(path) {
                page.model.edit { page.model.replace(NSRange(location: 0, length: page.text.length), new) }
            } else {
                do { try Files.writeAtomic(path, new) } catch { window.toast("\(Paths.basename(path)): \(error.localizedDescription)") }
            }
        }
        window.toast("Replaced \(changed) occurrence\(changed == 1 ? "" : "s")")
        run()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .file = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .hit = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let t = NSTextField(labelWithString: "")
        t.lineBreakMode = .byTruncatingTail
        switch rows[row] {
        case let .file(p):
            t.stringValue = Paths.relative(p, to: root)
            t.font = .systemFont(ofSize: 12, weight: .semibold)
        case let .hit(h):
            let s = NSMutableAttributedString(string: "\(h.line + 1)  ", attributes: [.foregroundColor: NSColor.tertiaryLabelColor,
                                                                                   .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)])
            s.append(NSAttributedString(string: h.before, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)]))
            s.append(NSAttributedString(string: h.match, attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12, weight: .bold),
                                                                      .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.3)]))
            s.append(NSAttributedString(string: h.after, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)]))
            t.attributedStringValue = s
        }
        let cell = NSTableCellView()
        cell.textField = t
        fill(cell, with: t, insets: NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 4))
        return cell
    }

    @objc private func clicked() {
        let r = table.clickedRow
        guard r >= 0, r < rows.count, case let .hit(h) = rows[r] else { return }
        window.openAndSelect(h.path, line: h.line, start: h.start, end: h.end)
    }
}

// MARK: - symbols

/// Typst's symbols, searchable by name or kind; click one to insert it.
final class SymbolLibraryView: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSearchFieldDelegate {
    let view = NSView()
    let field = NSSearchField()
    private let kinds = NSPopUpButton()
    private let collection = NSCollectionView()
    private let empty = dimLabel("No symbols match.", size: NSFont.systemFontSize)
    private var all: [TypstCore.Symbol] = []
    private(set) var shown: [TypstCore.Symbol] = []
    private let onPick: (String, String) -> Void
    private var loading = false

    init(onPick: @escaping (String, String) -> Void) {
        self.onPick = onPick
        super.init()
        field.placeholderString = "Search symbols"
        field.delegate = self
        kinds.addItems(withTitles: TypstCore.kinds)
        kinds.toolTip = "Kind of symbol"
        kinds.onAction { [weak self] in self?.filter() }
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 40, height: 40)
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        collection.collectionViewLayout = layout
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        collection.register(SymbolItem.self, forItemWithIdentifier: SymbolItem.id)
        let sv = NSScrollView()
        sv.documentView = collection
        sv.hasVerticalScroller = true
        sv.drawsBackground = false
        let top = hstack([field, kinds], spacing: 6)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let col = NSStackView(views: [top, empty, sv])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6
        col.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 0, right: 6)
        for v in [top, sv] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -12).isActive = true
        }
        empty.isHidden = true
        fill(view, with: col)
    }

    /// Built on first show: Typst's library takes a moment.
    func load() {
        guard all.isEmpty, !loading else { return }
        loading = true
        background({ TypstCore.symbols() }, done: { [weak self] (syms: [TypstCore.Symbol]) in
            self?.all = syms
            self?.filter()
        })
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    func filter() {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let kind = kinds.indexOfSelectedItem
        let words = text.split(separator: " ").map(String.init)
        shown = all.filter { s in
            (kind <= 0 || s.kind == TypstCore.kinds[kind]) && (s.glyph == text || words.allSatisfy { s.name.lowercased().contains($0) })
        }
        empty.isHidden = !shown.isEmpty || all.isEmpty
        collection.reloadData()
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { shown.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: SymbolItem.id, for: indexPath) as! SymbolItem
        let s = shown[indexPath.item]
        item.set(s)
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let i = indexPaths.first?.item, i < shown.count else { return }
        onPick(shown[i].name, shown[i].glyph)
        collectionView.deselectAll(nil)
    }
}

private final class SymbolItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("symbol")
    private let glyph = NSTextField(labelWithString: "")

    override func loadView() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.cornerRadius = 6
        glyph.font = .systemFont(ofSize: 20)
        glyph.alignment = .center
        glyph.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(glyph)
        NSLayoutConstraint.activate([
            glyph.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            glyph.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor),
        ])
        view = v
    }

    func set(_ s: TypstCore.Symbol) {
        glyph.stringValue = s.kind == "Spaces" ? "␣" : s.glyph
        let codes = s.glyph.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
        view.toolTip = "\(s.glyph)  \(s.name)\n\(codes)"
        view.setAccessibilityLabel(s.name)
    }

    override var isSelected: Bool {
        didSet { view.layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3).cgColor : nil }
    }
}

// MARK: - documentation index

/// typst.app/docs as a searchable tree; a click opens the page.
final class DocsIndexView: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    let view = NSView()
    let field = NSSearchField()
    private let outline = NSOutlineView()
    private let status = dimLabel("")
    private var nodes: [DocNode] = []
    var nodeCount: Int { nodes.count }
    private var results: [(DocNode, String)]?
    private let onOpen: (String) -> Void
    private var loaded = false

    init(onOpen: @escaping (String) -> Void) {
        self.onOpen = onOpen
        super.init()
        field.placeholderString = "Search the documentation"
        field.delegate = self
        let reload = iconButton("arrow.clockwise", "Reload from typst.app") { [weak self] in self?.load(refresh: true) }
        let col0 = NSTableColumn(identifier: .init("d"))
        outline.addTableColumn(col0)
        outline.outlineTableColumn = col0
        outline.headerView = nil
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        outline.usesAutomaticRowHeights = true
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 4
        let sv = scroller(outline)
        sv.drawsBackground = false
        let top = hstack([field, reload], spacing: 6)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let col = NSStackView(views: [top, status, sv])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6
        col.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 0, right: 6)
        for v in [top, sv, status] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -12).isActive = true
        }
        fill(view, with: col)
    }

    func load(refresh: Bool = false) {
        if loaded && !refresh { return }
        loaded = true
        status.stringValue = "Loading the documentation index…"
        status.isHidden = false
        background({ DocIndex.load(refresh: refresh) }, done: { [weak self] r in
            guard let self else { return }
            switch r {
            case let .success((nodes, note)):
                self.nodes = nodes
                self.status.stringValue = note ?? ""
                self.status.isHidden = note == nil
                self.outline.reloadData()
            case let .failure(e):
                self.status.stringValue = "Could not load the index: \(e)"
                self.loaded = false
            }
        })
    }

    func controlTextDidChange(_ obj: Notification) {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        results = q.isEmpty ? nil : DocIndex.matches(nodes, query: q)
        outline.reloadData()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let results { return item == nil ? results.count : 0 }
        if let n = item as? DocNode { return n.children.count }
        return nodes.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let results { return results[index].0 }
        if let n = item as? DocNode { return n.children[index] }
        return nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        results == nil && !((item as? DocNode)?.children.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? DocNode else { return nil }
        let title = NSTextField(labelWithString: n.title)
        title.lineBreakMode = .byTruncatingTail
        if n.url == nil {
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
        }
        var views: [NSView] = [title]
        if let trail = results?.first(where: { $0.0 === n })?.1, !trail.isEmpty {
            let sub = dimLabel(trail, size: 10)
            sub.lineBreakMode = .byTruncatingTail
            views.append(sub)
        }
        let cell = NSTableCellView()
        cell.textField = title
        let st = vstack(views, spacing: 1)
        fill(cell, with: st, insets: NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
        return cell
    }

    @objc private func clicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? DocNode else { return }
        if let url = n.url { onOpen(url) }
        if !n.children.isEmpty, results == nil {
            if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
        }
    }
}
