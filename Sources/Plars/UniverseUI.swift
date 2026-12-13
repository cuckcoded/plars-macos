import AppKit
import WebKit
import PlarsKit
import PlarsCore

// Typst Universe: browse and search the packages and templates on
// packages.typst.org, read their READMEs, bookmark and download them, start
// projects from templates, and manage the packages on this computer.

typealias UniverseShelf = Universe.Shelf

private let shelves: [(UniverseShelf, String, String)] = [
    (.all, "All", "square.grid.2x2"),
    (.packages, "Packages", "shippingbox"),
    (.templates, "Templates", "doc.richtext"),
    (.bookmarks, "Bookmarks", "star"),
    (.local, "On This Computer", "desktopcomputer"),
]

// MARK: - small building blocks shared with Preferences

/// A vertical page that scrolls, its content as wide as the view.
func scrollPage(_ content: NSView) -> NSScrollView {
    let sv = NSScrollView()
    sv.hasVerticalScroller = true
    sv.autohidesScrollers = true
    sv.drawsBackground = false
    let doc = FlippedView()
    doc.translatesAutoresizingMaskIntoConstraints = false
    sv.documentView = doc
    content.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(content)
    NSLayoutConstraint.activate([
        doc.leadingAnchor.constraint(equalTo: sv.contentView.leadingAnchor),
        doc.trailingAnchor.constraint(equalTo: sv.contentView.trailingAnchor),
        doc.topAnchor.constraint(equalTo: sv.contentView.topAnchor),
        doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor),
        content.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        content.topAnchor.constraint(equalTo: doc.topAnchor),
        content.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
    ])
    return sv
}

/// A row of a settings-like list: a title, an optional subtitle, and controls at the end.
func prefRow(_ title: String, subtitle: String? = nil, selectable: Bool = false, mono: Bool = false, suffix: [NSView] = []) -> NSView {
    let t = label(title, size: 13)
    t.isSelectable = selectable
    if mono { t.font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
    t.lineBreakMode = .byTruncatingMiddle
    var text: [NSView] = [t]
    if let subtitle, !subtitle.isEmpty {
        let s = label(subtitle, size: 11, color: .secondaryLabelColor, wraps: true, selectable: selectable)
        text.append(s)
    }
    let col = vstack(text, spacing: 2)
    // the spacer takes the slack, so the controls sit at the right edge
    let row = hstack(suffix.isEmpty ? [col] : [col, spacer()] + suffix, spacing: 8)
    row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10)
    return row
}

/// A titled group of rows in a rounded box, like libadwaita's preferences groups.
func prefGroup(_ title: String?, description: String? = nil, headerSuffix: NSView? = nil, rows: [NSView]) -> NSView {
    var views: [NSView] = []
    if title != nil || headerSuffix != nil {
        var head: [NSView] = []
        if let title { head.append(label(title, size: 13, weight: .bold)) }
        head.append(spacer())
        if let headerSuffix { head.append(headerSuffix) }
        views.append(hstack(head, spacing: 6))
    }
    if let description { views.append(label(description, size: 11, color: .secondaryLabelColor, wraps: true)) }
    let box = NSBox()
    box.boxType = .custom
    box.cornerRadius = 8
    box.borderColor = NSColor.separatorColor
    box.fillColor = NSColor.controlBackgroundColor
    box.borderWidth = 1
    box.titlePosition = .noTitle
    box.contentViewMargins = .zero
    var inner: [NSView] = []
    for (i, r) in rows.enumerated() {
        if i > 0 { inner.append(separator()) }
        inner.append(r)
    }
    let stack = vstack(inner, spacing: 0)
    for v in inner { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    if let cv = box.contentView { fill(cv, with: stack) }
    views.append(box)
    let g = vstack(views, spacing: 6)
    for v in views { v.widthAnchor.constraint(equalTo: g.widthAnchor).isActive = true }
    return g
}

private func linkButton(_ url: String, _ tip: String) -> NSButton {
    // the URL comes from the package's own metadata
    iconButton("arrow.up.right.square", tip) { if let u = URL(string: url) { openLink(u) } }
}

private func thumbnail(_ file: String, done: @escaping (NSImage) -> Void) {
    DispatchQueue.global(qos: .utility).async {
        guard let d = Net.thumbnail(file), let img = NSImage(data: d) else { return }
        DispatchQueue.main.async { done(img) }
    }
}

// MARK: - the window

final class UniverseWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, WKNavigationDelegate {
    private weak var host: MainWindow?
    private let settings = Settings.shared
    private var packages: [Universe.Package] = []
    private var shown: [Universe.Package] = []
    private var shelf: UniverseShelf = .all
    private var filters = Universe.Filters()
    private var disciplines: [String] = []
    private var toasts: ToastOverlay!

    private let sidebar = NSTableView()
    private let content = NSView()
    // results
    private let resultsView = NSView()
    private let search = NSSearchField()
    private var filterButton: NSButton!
    private let banner = label("", size: 12, color: .secondaryLabelColor)
    private let list = NSTableView()
    private var listScroll: NSScrollView!
    private let spinner = NSProgressIndicator()
    private let errorPage = StatusPage(icon: "wifi.slash", title: "Typst Universe Is Unavailable", detail: "")
    private let emptyPage = StatusPage(icon: "magnifyingglass", title: "Nothing Found", detail: "Try other words or fewer filters.")
    private(set) var state = "loading"
    // a package's page
    private var packageView: NSView?
    private(set) var shownPackage: String?
    private var readme: WKWebView?
    private var readmeBase = ""
    // on this computer
    private var localView: NSView?
    private var newProject: NewProjectSheet?

    init(owner: MainWindow) {
        self.host = owner
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Typst Universe"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 720, height: 480)
        super.init(window: w)
        w.delegate = self
        build()
        w.center()
        load(refresh: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        newProject?.window?.close()
        host?.universeClosed()
    }

    private func build() {
        guard let w = window else { return }
        let root = NSView()
        w.contentView = root

        // sidebar
        let col = NSTableColumn(identifier: .init("shelf"))
        sidebar.addTableColumn(col)
        sidebar.headerView = nil
        sidebar.rowHeight = 28
        sidebar.style = .sourceList
        sidebar.dataSource = self
        sidebar.delegate = self
        let side = scroller(sidebar)
        let sideHost = NSVisualEffectView()
        sideHost.material = .sidebar
        sideHost.blendingMode = .behindWindow
        fill(sideHost, with: side, insets: NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0))

        // results
        search.placeholderString = "Search packages and templates"
        search.delegate = self
        search.sendsSearchStringImmediately = false
        search.target = self
        search.action = #selector(searchChanged)
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        filterButton = button("Filter") { [weak self] in self?.showFilterMenu() }
        filterButton.toolTip = "Sort and filter"
        let reload = iconButton("arrow.clockwise", "Reload the package list") { [weak self] in self?.load(refresh: true) }
        let bar = hstack([search, spacer(), reload, filterButton], spacing: 8)
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        banner.isHidden = true
        banner.lineBreakMode = .byTruncatingTail

        let lcol = NSTableColumn(identifier: .init("pkg"))
        list.addTableColumn(lcol)
        list.headerView = nil
        list.dataSource = self
        list.delegate = self
        list.target = self
        list.action = #selector(packageClicked)
        list.intercellSpacing = NSSize(width: 0, height: 0)
        listScroll = scroller(list)
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        let retry = button("Try Again") { [weak self] in self?.load(refresh: true) }
        errorPage.extra.addArrangedSubview(retry)

        let body = NSView()
        fill(body, with: listScroll)
        fill(body, with: errorPage)
        fill(body, with: emptyPage)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: body.centerXAnchor),
                                     spinner.centerYAnchor.constraint(equalTo: body.centerYAnchor)])
        let sep = separator()
        for v in [bar, banner, sep, body] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            resultsView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: resultsView.topAnchor),
            bar.leadingAnchor.constraint(equalTo: resultsView.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: resultsView.trailingAnchor),
            banner.topAnchor.constraint(equalTo: bar.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: resultsView.leadingAnchor, constant: 14),
            banner.trailingAnchor.constraint(equalTo: resultsView.trailingAnchor, constant: -14),
            sep.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 2),
            sep.leadingAnchor.constraint(equalTo: resultsView.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: resultsView.trailingAnchor),
            body.topAnchor.constraint(equalTo: sep.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: resultsView.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: resultsView.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: resultsView.bottomAnchor),
        ])
        fill(content, with: resultsView)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(sideHost)
        split.addArrangedSubview(content)
        split.setHoldingPriority(.init(270), forSubviewAt: 0)
        sideHost.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        sideHost.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        fill(root, with: split)
        toasts = ToastOverlay(host: root)
        DispatchQueue.main.async { split.setPosition(210, ofDividerAt: 0) }
        sidebar.reloadData()
        sidebar.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        setState("loading")
    }

    private func toast(_ text: String) { toasts.show(text) }

    private func setState(_ s: String) {
        state = s
        listScroll.isHidden = s != "list"
        errorPage.isHidden = s != "error"
        emptyPage.isHidden = s != "empty"
        if s == "loading" { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    // MARK: loading and filtering

    private func load(refresh: Bool) {
        if packages.isEmpty { setState("loading") }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = Net.loadIndex(refresh: refresh)
            DispatchQueue.main.async {
                guard let self else { return }
                switch r {
                case let .success((pkgs, note)):
                    self.banner.stringValue = note ?? ""
                    self.banner.isHidden = note == nil
                    self.disciplines = Array(Set(pkgs.flatMap { $0.latest.disciplines })).sorted()
                    self.packages = pkgs
                    self.refilter()
                    if self.shelf == .local { self.rebuildLocal() }
                case let .failure(e) where self.packages.isEmpty:
                    self.errorPage.set(title: "Typst Universe Is Unavailable", detail: e.message)
                    self.setState("error")
                case let .failure(e):
                    self.toast(e.message)
                }
            }
        }
    }

    /// Show `shelf`, from the editor's menus or the sidebar.
    func open(shelf: UniverseShelf) {
        guard let i = shelves.firstIndex(where: { $0.0 == shelf }) else { return }
        if sidebar.selectedRow != i {
            sidebar.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false) // comes back here
            return
        }
        self.shelf = shelf
        window?.subtitle = shelves[i].1
        if shelf == .local {
            closePackage()
            resultsView.isHidden = true
            rebuildLocal()
        } else {
            localView?.removeFromSuperview()
            localView = nil
            resultsView.isHidden = false
            closePackage()
            refilter()
        }
    }

    private func refilter() {
        guard !packages.isEmpty else { return }
        let n = filters.count
        filterButton.title = n == 0 ? "Filter" : "Filter (\(n))"
        shown = Universe.filter(packages, query: Universe.Query(search.stringValue), shelf: shelf, filters: filters,
                                bookmarks: Set(settings.data.bookmarks), now: Int(Date().timeIntervalSince1970))
        list.reloadData()
        list.scrollRowToVisible(0)
        setState(shown.isEmpty ? "empty" : "list")
    }

    @objc private func searchChanged() { refilter() }

    func controlTextDidChange(_ obj: Notification) { refilter() }

    private func isBookmarked(_ name: String) -> Bool { settings.data.bookmarks.contains(name) }

    private func setBookmark(_ name: String, _ on: Bool) {
        settings.set("bookmarks") { d in
            d.bookmarks.removeAll { $0 == name }
            if on { d.bookmarks.append(name) }
        }
        if shelf == .bookmarks { refilter() }
    }

    /// Search again from a link on a package's page.
    private func searchFor(_ text: String) {
        search.stringValue = text
        closePackage()
        refilter()
    }

    private func find(_ name: String) -> Universe.Package? { packages.first { $0.latest.name == name } }

    private func showFilterMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let head = { (t: String) in
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        head("Sort")
        for (l, key) in [("Best Match", "best"), ("Last Updated", "updated"), ("Newest", "new")] {
            let i = NSMenuItem(l) { [weak self] in
                self?.filters.sort = key
                self?.refilter()
            }
            i.state = filters.sort == key ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())
        head("Filter")
        let cats = NSMenu()
        for (title, slugs) in [("Packages", Universe.categories[0]), ("Templates", Universe.categories[1])] {
            let h = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            h.isEnabled = false
            cats.addItem(h)
            for slug in slugs {
                let i = NSMenuItem(Universe.label(slug)) { [weak self] in self?.toggle(\.categories, slug) }
                i.state = filters.categories.contains(slug) ? .on : .off
                cats.addItem(i)
            }
        }
        let catItem = NSMenuItem(title: "Categories", action: nil, keyEquivalent: "")
        catItem.submenu = cats
        menu.addItem(catItem)
        let discs = NSMenu()
        for d in disciplines {
            let i = NSMenuItem(Universe.label(d)) { [weak self] in self?.toggle(\.disciplines, d) }
            i.state = filters.disciplines.contains(d) ? .on : .off
            discs.addItem(i)
        }
        let discItem = NSMenuItem(title: "Disciplines", action: nil, keyEquivalent: "")
        discItem.submenu = discs
        menu.addItem(discItem)
        menu.addItem(.separator())
        let recent = NSMenuItem("Only Updated in the Last Year") { [weak self] in
            self?.filters.recent.toggle()
            self?.refilter()
        }
        recent.state = filters.recent ? .on : .off
        menu.addItem(recent)
        let repo = NSMenuItem("Only With a Repository") { [weak self] in
            self?.filters.repo.toggle()
            self?.refilter()
        }
        repo.state = filters.repo ? .on : .off
        menu.addItem(repo)
        menu.addItem(NSMenuItem("Clear Filters") { [weak self] in
            guard let self else { return }
            let sort = self.filters.sort
            self.filters = Universe.Filters()
            self.filters.sort = sort
            self.refilter()
        })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: filterButton.isFlipped ? filterButton.bounds.height + 4 : -4), in: filterButton)
    }

    private func toggle(_ key: WritableKeyPath<Universe.Filters, Set<String>>, _ item: String) {
        if filters[keyPath: key].contains(item) { filters[keyPath: key].remove(item) } else { filters[keyPath: key].insert(item) }
        refilter()
    }

    /// Turn on one filter, from a chip on a package's page.
    private func setFilter(_ key: WritableKeyPath<Universe.Filters, Set<String>>, _ item: String) {
        filters[keyPath: key].insert(item)
        closePackage()
        refilter()
    }

    private func startProject(spec: String, name: String) {
        guard let host else { return }
        newProject?.window?.close()
        let sheet = NewProjectSheet(owner: host, spec: spec, name: name)
        newProject = sheet
        if let win = window, let sw = sheet.window { win.beginSheet(sw) }
    }

    // MARK: tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === sidebar ? shelves.count : shown.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if tableView === sidebar { return 28 }
        return shown[row].isTemplate ? 100 : 76
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === sidebar {
            let (_, title, icon) = shelves[row]
            let img = NSImageView(image: symbol(icon, title) ?? NSImage())
            img.contentTintColor = .controlAccentColor
            return hstack([img, label(title, size: 13)], spacing: 8)
        }
        let pkg = shown[row]
        let r = pkg.latest
        let title = NSMutableAttributedString(string: r.name, attributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        title.append(NSAttributedString(string: "  \(r.version)", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]))
        let t = NSTextField(labelWithAttributedString: title)
        t.lineBreakMode = .byTruncatingTail
        let desc = label(r.description, size: 12, wraps: true)
        desc.maximumNumberOfLines = 2
        desc.lineBreakMode = .byTruncatingTail
        desc.cell?.truncatesLastVisibleLine = true
        var bits = r.categories.map(Universe.label)
        if let a = r.authors.first { bits.append(Universe.author(a).0) }
        bits.append(Universe.date(r.updatedAt))
        let meta = dimLabel(bits.joined(separator: " · "), size: 11)
        let text = vstack([t, desc, meta], spacing: 3)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let star = toggleButton(isBookmarked(r.name) ? "star.fill" : "star", "Bookmark", on: isBookmarked(r.name)) { _ in }
        star.onAction { [weak self, weak star] in
            guard let star else { return }
            let on = star.state == .on
            star.image = symbol(on ? "star.fill" : "star", "Bookmark")
            self?.setBookmark(r.name, on)
        }
        var views: [NSView] = []
        if pkg.isTemplate {
            let pic = NSImageView()
            pic.imageScaling = .scaleProportionallyUpOrDown
            pic.wantsLayer = true
            pic.layer?.cornerRadius = 4
            pic.layer?.borderWidth = 1
            pic.layer?.borderColor = NSColor.separatorColor.cgColor
            pic.widthAnchor.constraint(equalToConstant: 64).isActive = true
            pic.heightAnchor.constraint(equalToConstant: 83).isActive = true
            thumbnail(r.thumbnail) { [weak pic] img in pic?.image = img }
            views.append(pic)
        }
        views += [text, spacer(), star]
        let s = hstack(views, spacing: 12, align: .centerY)
        s.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        return s
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard (notification.object as? NSTableView) === sidebar, sidebar.selectedRow >= 0 else { return }
        open(shelf: shelves[sidebar.selectedRow].0)
    }

    @objc private func packageClicked() {
        let row = list.clickedRow
        guard row >= 0, row < shown.count else { return }
        showPackage(shown[row], index: 0)
    }

    // MARK: a package's page

    private func closePackage() {
        packageView?.removeFromSuperview()
        packageView = nil
        readme = nil
        shownPackage = nil
        resultsView.isHidden = shelf == .local
    }

    /// Show the page of release `index` of `pkg`.
    private func showPackage(_ pkg: Universe.Package, index: Int) {
        closePackage()
        let r = pkg.releases[index]
        let latest = pkg.latest
        let spec = r.spec
        shownPackage = r.name

        // the side column
        var side: [NSView] = []
        if r.template {
            let pic = NSImageView()
            pic.imageScaling = .scaleProportionallyUpOrDown
            pic.heightAnchor.constraint(equalToConstant: 320).isActive = true
            thumbnail(r.thumbnail) { [weak pic] img in pic?.image = img }
            side.append(pic)
        }
        let name = label(r.name, size: 24, weight: .bold, wraps: true)
        let version = dimLabel(index == 0 ? r.version : "\(r.version) (newest is \(latest.version))", size: 13)
        let desc = label(r.description, size: 13, wraps: true, selectable: true)
        side.append(vstack([name, version, desc], spacing: 6))
        var buttons: [NSView] = []
        if r.template {
            let b = button("Create Project…") { [weak self] in self?.startProject(spec: spec, name: r.name) }
            b.bezelColor = .controlAccentColor
            buttons.append(b)
        }
        buttons.append(downloadButton(name: r.name, version: r.version))
        side.append(hstack(buttons, spacing: 8))

        var usage = [codeRow("#import \"\(spec)\"")]
        if r.template { usage.append(codeRow("typst init \(spec)")) }
        side.append(prefGroup("How to Use", rows: usage))

        var about: [NSView] = []
        for a in r.authors {
            let (n, url) = Universe.author(a)
            var suffix: [NSView] = []
            if let url { suffix.append(linkButton(url, "Author’s page")) }
            suffix.append(iconButton("magnifyingglass", "More by this author") { [weak self] in self?.searchFor("author:\"\(n)\"") })
            about.append(prefRow("Author", subtitle: n, selectable: true, suffix: suffix))
        }
        about.append(prefRow("License", subtitle: r.license, selectable: true))
        about.append(prefRow("Current version", subtitle: latest.version, selectable: true))
        about.append(prefRow("Last updated", subtitle: Universe.date(latest.updatedAt)))
        about.append(prefRow("First released", subtitle: Universe.date(pkg.firstReleased)))
        if let c = r.compiler { about.append(prefRow("Minimum Typst version", subtitle: c, selectable: true)) }
        for (title, url) in [("Repository", r.repository), ("Homepage", r.homepage)] {
            if let url { about.append(prefRow(title, subtitle: url, selectable: true, suffix: [linkButton(url, "Open in the web browser")])) }
        }
        for (title, slugs, key) in [("Categories", r.categories, \Universe.Filters.categories), ("Disciplines", r.disciplines, \Universe.Filters.disciplines)] {
            if slugs.isEmpty { continue }
            let chips: [NSView] = slugs.map { slug in
                let b = button(Universe.label(slug)) { [weak self] in self?.setFilter(key, slug) }
                b.bezelStyle = .inline
                b.toolTip = "Show everything in it"
                return b
            }
            let wrap = NSStackView(views: chips)
            wrap.orientation = .horizontal
            wrap.spacing = 4
            wrap.detachesHiddenViews = true
            about.append(prefRow(title, suffix: [wrap]))
        }
        if !r.keywords.isEmpty { about.append(prefRow("Keywords", subtitle: r.keywords.joined(separator: ", "), selectable: true)) }
        side.append(prefGroup("About", rows: about))

        var history: [NSView] = []
        for (i, rel) in pkg.releases.enumerated() {
            var suffix: [NSView] = []
            if i == index {
                suffix.append(NSImageView(image: symbol("checkmark") ?? NSImage()))
            } else {
                suffix.append(iconButton("chevron.right", "Show this version") { [weak self] in self?.showPackage(pkg, index: i) })
            }
            history.append(prefRow(rel.version, subtitle: Universe.date(rel.updatedAt), suffix: suffix))
        }
        side.append(prefGroup("Version History", rows: history))

        let sideStack = vstack(side, spacing: 18)
        sideStack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        for v in side { v.widthAnchor.constraint(equalTo: sideStack.widthAnchor, constant: -36).isActive = true }
        let sideScroll = scrollPage(sideStack)
        sideScroll.widthAnchor.constraint(equalToConstant: 380).isActive = true

        // the README
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false // READMEs are untrusted
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        readme = web
        readmeBase = "\(Universe.sources)/\(r.name)/\(r.version)/"
        web.loadHTMLString("<p style='opacity:.6;font-family:-apple-system,system-ui'>Loading the README…</p>", baseURL: nil)
        let base = readmeBase
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak web] in
            let res = Net.fetch(base + "README.md")
            let body: String
            switch res {
            case let .success(d): body = TypstCore.markdownHTML(String(decoding: d, as: UTF8.self))
            case let .failure(e) where e.message.contains("404"): body = "<p>This package has no README.</p>"
            case let .failure(e): body = "<p>Couldn’t load the README: \(e.message.replacingOccurrences(of: "<", with: "&lt;"))</p>"
            }
            let html = "<!DOCTYPE html><html><head><meta charset='utf-8'><style>\(Universe.readmeCSS)</style></head><body>\(body)</body></html>"
            DispatchQueue.main.async {
                guard self?.readmeBase == base else { return }
                web?.loadHTMLString(html, baseURL: URL(string: base))
            }
        }

        // the bar
        let back = iconButton("chevron.left", "Back") { [weak self] in self?.closePackage() }
        let star = toggleButton(isBookmarked(r.name) ? "star.fill" : "star", "Bookmark", on: isBookmarked(r.name)) { _ in }
        star.onAction { [weak self, weak star] in
            guard let star else { return }
            let on = star.state == .on
            star.image = symbol(on ? "star.fill" : "star", "Bookmark")
            self?.setBookmark(r.name, on)
        }
        let site = linkButton("\(Universe.website)/\(r.name)/\(r.version)/", "Open on typst.app")
        let bar = hstack([back, label(r.name, size: 13, weight: .semibold), spacer(), site, star], spacing: 8)
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 12)

        let page = NSView()
        let sep = separator()
        let vsep = NSBox()
        vsep.boxType = .separator
        for v in [bar, sep, web, vsep, sideScroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: page.topAnchor),
            bar.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            web.topAnchor.constraint(equalTo: sep.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            web.bottomAnchor.constraint(equalTo: page.bottomAnchor),
            vsep.topAnchor.constraint(equalTo: sep.bottomAnchor),
            vsep.bottomAnchor.constraint(equalTo: page.bottomAnchor),
            vsep.leadingAnchor.constraint(equalTo: web.trailingAnchor),
            vsep.widthAnchor.constraint(equalToConstant: 1),
            sideScroll.topAnchor.constraint(equalTo: sep.bottomAnchor),
            sideScroll.leadingAnchor.constraint(equalTo: vsep.trailingAnchor),
            sideScroll.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            sideScroll.bottomAnchor.constraint(equalTo: page.bottomAnchor),
        ])
        resultsView.isHidden = true
        fill(content, with: page)
        packageView = page
    }

    /// A line to copy, e.g. the import.
    private func codeRow(_ code: String) -> NSView {
        let copy = iconButton("doc.on.doc", "Copy") { [weak self] in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            self?.toast("Copied")
        }
        return prefRow(code, selectable: true, mono: true, suffix: [copy])
    }

    /// Download a release into Typst's package cache for offline use, or
    /// remove the download.
    private func downloadButton(name: String, version: String) -> NSButton {
        let dir = TypstCore.packageDirs().cache.map { Paths.join($0, "preview/\(name)/\(version)") }
        let b = NSButton(title: "", target: nil, action: nil)
        b.bezelStyle = .rounded
        let update = { [weak b] in
            let have = dir.map(Paths.exists) ?? false
            b?.title = have ? "Remove Download" : "Download"
            b?.toolTip = have ? "Remove it from Typst’s package cache" : "Keep a copy for working offline"
        }
        update()
        let spec = "@preview/\(name):\(version)"
        b.onAction { [weak self, weak b] in
            guard let dir else { return }
            if Paths.exists(dir) {
                confirm(self?.window, title: "Remove the download of \(spec)?",
                        message: "It is deleted from Typst’s package cache. It is downloaded again when a document needs it.",
                        ok: "Remove", destructive: true) { ok in
                    guard ok else { return }
                    do { try FileManager.default.removeItem(atPath: dir) } catch { self?.toast(error.localizedDescription) }
                    update()
                }
                return
            }
            b?.isEnabled = false
            b?.title = "Downloading…"
            DispatchQueue.global(qos: .userInitiated).async {
                let r = TypstCore.obtainPackage(spec: spec)
                DispatchQueue.main.async {
                    b?.isEnabled = true
                    update()
                    if case let .failure(e) = r { self?.toast(e.message) }
                }
            }
        }
        return b
    }

    // links in a README open in the browser, or here for other Typst Universe packages
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = navigationAction.request.url else { return decisionHandler(.cancel) }
        let url = u.absoluteString
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if mainFrame, Links.withoutFragment(u) == readmeBase || url == "about:blank" {
            decisionHandler(.allow) // our own page (or its placeholder), or a jump within it
            return
        }
        decisionHandler(.cancel)
        // a README is someone else's HTML: nothing but a click leaves the page
        // (no meta refresh, no iframes loading other sites)
        guard navigationAction.navigationType == .linkActivated, mainFrame else { return }
        if url.hasPrefix(Universe.website), let n = url.dropFirst(Universe.website.count).split(separator: "/").first, let pkg = find(String(n)) {
            showPackage(pkg, index: 0)
        } else {
            openLink(u)
        }
    }

    // MARK: on this computer

    private func rebuildLocal() {
        localView?.removeFromSuperview()
        let dirs = TypstCore.packageDirs()
        var groups: [NSView] = []

        let add = hstack([
            button("New…") { [weak self] in self?.newLocalPackage() },
            button("Add Folder…") { [weak self] in self?.addFolder() },
        ], spacing: 6)
        let mine = dirs.data.map(Universe.installed) ?? []
        var rows: [NSView] = []
        if mine.isEmpty { rows.append(prefRow("No local packages yet", subtitle: "Make one, or add a folder you have")) }
        for p in mine {
            var suffix: [NSView] = []
            if p.template {
                suffix.append(iconButton("doc.badge.plus", "Create a project from this template") { [weak self] in self?.startProject(spec: p.spec, name: p.name) })
            }
            suffix.append(iconButton("square.and.pencil", "Open in a new Plars window") {
                (NSApp.delegate as? AppDelegate)?.openWindow(folder: p.dir)
            })
            suffix.append(iconButton("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p.dir)]) })
            suffix.append(iconButton("trash", "Move to Trash") { [weak self] in
                // your own work: ask, like the file tree does
                confirm(self?.window, title: "Move \(p.spec) to the Trash?", message: "Its folder goes to the Trash; you can restore it from there in Finder.",
                        ok: "Move to Trash", destructive: true) { ok in
                    guard ok else { return }
                    do {
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: p.dir), resultingItemURL: nil)
                        self?.rebuildLocal()
                    } catch {
                        self?.toast(error.localizedDescription)
                    }
                }
            })
            rows.append(prefRow(p.spec, subtitle: p.description, suffix: suffix))
        }
        groups.append(prefGroup("Your Packages", description: dirs.data.map { "Imported as @local/name:version. Kept in \(Paths.tilde($0))" },
                                headerSuffix: add, rows: rows))

        let downloaded = dirs.cache.map(Universe.installed) ?? []
        var crow: [NSView] = []
        if downloaded.isEmpty { crow.append(prefRow("Nothing downloaded yet")) }
        var total: Int64 = 0
        for p in downloaded {
            let size = Files.size(p.dir)
            total += size
            var suffix: [NSView] = []
            if p.template {
                suffix.append(iconButton("doc.badge.plus", "Create a project from this template") { [weak self] in self?.startProject(spec: p.spec, name: p.name) })
            }
            if p.namespace == "preview", let pkg = find(p.name) {
                suffix.append(iconButton("chevron.right", "Show on Typst Universe") { [weak self] in
                    let idx = pkg.releases.firstIndex { $0.version == p.version } ?? 0
                    self?.open(shelf: .all)
                    self?.showPackage(pkg, index: idx)
                })
            }
            suffix.append(iconButton("trash", "Remove the download") { [weak self] in
                confirm(self?.window, title: "Remove the download of \(p.spec)?",
                        message: "It is deleted from Typst’s package cache. It is downloaded again when a document needs it.",
                        ok: "Remove", destructive: true) { ok in
                    guard ok else { return }
                    do {
                        try FileManager.default.removeItem(atPath: p.dir)
                        self?.rebuildLocal()
                    } catch {
                        self?.toast(error.localizedDescription)
                    }
                }
            })
            crow.append(prefRow(p.spec, subtitle: Files.formatSize(size), suffix: suffix))
        }
        groups.append(prefGroup("Downloaded from Typst Universe",
                                description: dirs.cache.map { "\(Files.formatSize(total)) in \(Paths.tilde($0)). Removed packages are downloaded again when a document needs them." },
                                rows: crow))

        let refresh = iconButton("arrow.clockwise", "Look again") { [weak self] in self?.rebuildLocal() }
        let bar = hstack([label("On This Computer", size: 13, weight: .semibold), spacer(), refresh], spacing: 8)
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 12)
        let stack = vstack(groups, spacing: 24)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        for g in groups { g.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true }
        let page = NSView()
        let sv = scrollPage(stack)
        let sep = separator()
        for v in [bar, sep, sv] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: page.topAnchor),
            bar.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            sv.topAnchor.constraint(equalTo: sep.bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: page.bottomAnchor),
        ])
        fill(content, with: page)
        localView = page
    }

    private func newLocalPackage() {
        guard let data = TypstCore.packageDirs().data, let win = window else { return }
        let name = NSTextField(string: "")
        name.placeholderString = "Name"
        let version = NSTextField(string: "0.1.0")
        version.placeholderString = "Version"
        let template = NSButton(checkboxWithTitle: "Template — projects can be started from it", target: nil, action: nil)
        let form = vstack([name, version, template], spacing: 8)
        form.frame = NSRect(x: 0, y: 0, width: 300, height: 84)
        for f in [name, version] { f.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        let alert = NSAlert()
        alert.messageText = "New Local Package"
        alert.informativeText = "Documents import it as @local/name:version."
        alert.accessoryView = form
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: win) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn else { return }
            let n = name.stringValue.trimmingCharacters(in: .whitespaces), v = version.stringValue.trimmingCharacters(in: .whitespaces)
            let spec = "@local/\(n):\(v)"
            if let e = TypstCore.checkSpec(spec) {
                self.toast("\(spec): \(e)")
                return
            }
            let dir = Paths.join(data, "local/\(n)/\(v)")
            do {
                try Universe.scaffold(dir: dir, name: n, version: v, template: template.state == .on)
            } catch {
                self.toast("\(spec): \(error.localizedDescription)")
                return
            }
            self.rebuildLocal()
            (NSApp.delegate as? AppDelegate)?.openWindow(folder: dir)
        }
    }

    /// Copy a package folder into the local packages, where its typst.toml says.
    private func addFolder() {
        guard let win = window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a package folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.beginSheetModal(for: win) { [weak self] r in
            guard let self, r == .OK, let src = panel.url?.path else { return }
            let manifest = Files.readUTF8(Paths.join(src, "typst.toml")).map(TOML.parse) ?? [:]
            guard let name = manifest["package.name"]?.string, let version = manifest["package.version"]?.string,
                  let data = TypstCore.packageDirs().data else {
                self.toast("That folder has no typst.toml with a package name and version")
                return
            }
            let spec = "@local/\(name):\(version)"
            if let e = TypstCore.checkSpec(spec) {
                self.toast("\(spec): \(e)")
                return
            }
            let dest = Paths.join(data, "local/\(name)/\(version)")
            if Paths.exists(dest) {
                self.toast("\(spec) is already there")
                return
            }
            do {
                try FileManager.default.createDirectory(atPath: Paths.parent(dest), withIntermediateDirectories: true)
                try Files.copyAll(src, dest)
                self.toast("Added \(spec)")
                self.rebuildLocal()
            } catch {
                self.toast(error.localizedDescription)
            }
        }
    }

    // for the smoke test
    var resultCount: Int { shown.count }
    var packageCount: Int { packages.count }
    func searchForTest(_ text: String) {
        search.stringValue = text
        refilter()
    }
    func showFirstResultForTest() { if let p = shown.first { showPackage(p, index: 0) } }
}

// MARK: - New project from a template

/// What `typst init` does, as a sheet: a template, a name, a folder.
final class NewProjectSheet: NSWindowController {
    private weak var host: MainWindow?
    private let specField: NSTextField
    private let nameField: NSTextField
    private var parent = FileManager.default.homeDirectoryForCurrentUser.path
    private let where_ = label("", size: 12, color: .secondaryLabelColor)
    private var createButton: NSButton!
    private let spinner = NSProgressIndicator()
    private let error = label("", size: 11, color: .systemRed, wraps: true, selectable: true)

    init(owner: MainWindow, spec: String, name: String) {
        self.host = owner
        specField = NSTextField(string: spec)
        nameField = NSTextField(string: name)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 230), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "New Project from Template"
        super.init(window: w)
        let grid = NSGridView(views: [
            [label("Template", size: 13), specField],
            [label("Project name", size: 13), nameField],
            [label("Create in", size: 13), hstack([where_, spacer(), button("Choose…") { [weak self] in self?.choose() }], spacing: 6)],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        where_.stringValue = Paths.tilde(parent)
        where_.lineBreakMode = .byTruncatingHead
        for f in [specField, nameField] {
            f.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
            f.target = self
            f.action = #selector(validate)
        }
        createButton = button("Create") { [weak self] in self?.create() }
        createButton.keyEquivalent = "\r"
        let cancel = button("Cancel") { [weak self] in self?.dismiss() }
        cancel.keyEquivalent = "\u{1b}"
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        error.isHidden = true
        let buttons = hstack([spinner, spacer(), cancel, createButton], spacing: 8)
        let col = vstack([grid, error, buttons], spacing: 14)
        col.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for v in [grid, error, buttons] as [NSView] { v.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -40).isActive = true }
        let host = NSView()
        fill(host, with: col)
        w.contentView = host
        NotificationCenter.default.addObserver(self, selector: #selector(validate), name: NSControl.textDidChangeNotification, object: specField)
        NotificationCenter.default.addObserver(self, selector: #selector(validate), name: NSControl.textDidChangeNotification, object: nameField)
        validate()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func validate() {
        createButton.isEnabled = !specField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
            && !nameField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func choose() {
        guard let w = window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose where to create the project"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: w) { [weak self] r in
            guard let self, r == .OK, let p = panel.url?.path else { return }
            self.parent = p
            self.where_.stringValue = Paths.tilde(p)
        }
    }

    private func dismiss() {
        guard let w = window else { return }
        if let p = w.sheetParent { p.endSheet(w) } else { w.close() }
    }

    func create() {
        var spec = specField.stringValue.trimmingCharacters(in: .whitespaces)
        if !spec.hasPrefix("@") { spec = "@preview/" + spec }
        let dest = Paths.join(parent, nameField.stringValue.trimmingCharacters(in: .whitespaces))
        if Paths.exists(dest) {
            showError("\(Paths.tilde(dest)) already exists")
            return
        }
        spinner.startAnimation(nil)
        createButton.isEnabled = false
        error.isHidden = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = TypstCore.initTemplate(spec: spec, dest: dest)
            DispatchQueue.main.async {
                guard let self else { return }
                self.spinner.stopAnimation(nil)
                self.createButton.isEnabled = true
                switch r {
                case let .failure(e): self.showError(e.message)
                case .success:
                    self.dismiss()
                    self.host?.openFolder(dest, openMain: true)
                    self.host?.window?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    private func showError(_ text: String) {
        error.stringValue = text
        error.isHidden = false
    }

    // for the smoke test
    func setForTest(spec: String, name: String, parent: String) {
        specField.stringValue = spec
        nameField.stringValue = name
        self.parent = parent
        validate()
    }
}
