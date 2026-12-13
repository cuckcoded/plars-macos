import AppKit
import CoreImage
import WebKit
import PlarsKit
import PlarsCore

// The preview pane: tinymist's live web preview in a WKWebView, or the pages
// of the built-in renderer, with a bar of controls on top.

final class PreviewPane: NSObject, WKNavigationDelegate, WKUIDelegate {
    let view = NSView()
    let pages = PageView()
    private(set) var lockButton: NSButton!
    private(set) var followButton: NSButton!
    private var reloadButton: NSButton!
    private var inspectButton: NSButton!
    private var detachButton: NSButton!
    private let titleLabel = label("", size: NSFont.smallSystemFontSize, weight: .semibold)
    private let webView: WKWebView
    private let placeholder = StatusPage(icon: "doc.richtext", title: "No Preview", detail: "Open a Typst file to see it rendered here.")
    private var port = 0
    private(set) var mode = "empty"

    var onLock: (Bool) -> Void = { _ in }
    var onFollow: (Bool) -> Void = { _ in }
    var onDetach: () -> Void = {}
    var onReload: () -> Void = {}

    override init() {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: jumpHighlightJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        if #available(macOS 13.3, *) { webView.isInspectable = true }

        lockButton = toggleButton("lock.open", "Lock preview to this file") { [weak self] on in
            self?.updateLockIcon()
            self?.onLock(on)
        }
        followButton = toggleButton("location", "Follow cursor in preview") { [weak self] on in self?.onFollow(on) }
        reloadButton = iconButton("arrow.clockwise", "Reload preview") { [weak self] in
            guard let self else { return }
            if self.mode == "web" { self.webView.reload() }
            self.onReload()
        }
        inspectButton = iconButton("hammer", "Web inspector (debug the preview frontend)") { [weak self] in self?.showInspector() }
        detachButton = iconButton("macwindow.on.rectangle", "Open preview in a separate window") { [weak self] in self?.onDetach() }

        titleLabel.lineBreakMode = .byTruncatingMiddle
        let bar = hstack([titleLabel, spacer(), pages.controls, lockButton, followButton, reloadButton, inspectButton, detachButton], spacing: 4)
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)
        bar.translatesAutoresizingMaskIntoConstraints = false
        let sep = separator()
        sep.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        for v in [bar, sep, content] { view.addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 32),
            sep.topAnchor.constraint(equalTo: bar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: sep.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
        fill(content, with: placeholder)
        fill(content, with: webView)
        fill(content, with: pages.view)
        setMode("empty")
    }

    private func updateLockIcon() {
        let on = lockButton.state == .on
        lockButton.image = symbol(on ? "lock" : "lock.open")
        lockButton.toolTip = on ? "Preview locked to this file" : "Lock preview to this file"
    }

    /// Keep the lock icon in step when the main file is set from elsewhere.
    func lockChanged() { updateLockIcon() }

    func showURL(port: Int, title: String) {
        self.port = port
        titleLabel.stringValue = title
        if let url = URL(string: "http://127.0.0.1:\(port)") { webView.load(URLRequest(url: url)) }
        setMode("web")
    }

    /// Show the built-in renderer's pages.
    func showBitmap(title: String) {
        titleLabel.stringValue = title
        setMode("bitmap")
    }

    func showMessage(_ title: String, _ detail: String) {
        placeholder.set(title: title, detail: detail)
        titleLabel.stringValue = ""
        setMode("empty")
    }

    func setDetached(_ on: Bool) {
        detachButton.image = symbol(on ? "arrow.down.right.and.arrow.up.left" : "macwindow.on.rectangle")
        detachButton.toolTip = on ? "Return the preview to the main window" : "Open preview in a separate window"
    }

    var title: String { titleLabel.stringValue }
    var messageTitle: String { placeholder.title.stringValue }
    var currentURL: String? { webView.url?.absoluteString }

    private func setMode(_ m: String) {
        mode = m
        if lockButton != nil { updateLockIcon() }
        placeholder.isHidden = m != "empty"
        webView.isHidden = m != "web"
        pages.view.isHidden = m != "bitmap"
        pages.controls.isHidden = m != "bitmap"
        reloadButton.toolTip = m == "bitmap" ? "Recompile preview" : "Reload preview"
        inspectButton.isHidden = m != "web"
        if m == "empty", webView.url != nil {
            webView.loadHTMLString("", baseURL: nil)
        }
    }

    private func showInspector() {
        // WKWebView has no public call for this; use it when it is there
        let sel = NSSelectorFromString("_inspector")
        if webView.responds(to: sel), let obj = webView.perform(sel)?.takeUnretainedValue() as? NSObject {
            let show = NSSelectorFromString("show")
            if obj.responds(to: show) {
                obj.perform(show)
                return
            }
        }
        let a = NSAlert()
        a.messageText = "Web Inspector"
        a.informativeText = "Right-click the preview and choose Inspect Element."
        if let w = view.window { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    // keep the pane pinned to tinymist; open other links in the browser
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = navigationAction.request.url else { return decisionHandler(.cancel) }
        // tinymist's own page, exactly: a prefix test let port 1234 match 12345
        if Links.isOrigin(u, scheme: "http", host: "127.0.0.1", port: port) || u.absoluteString == "about:blank" {
            return decisionHandler(.allow)
        }
        decisionHandler(.cancel)
        // links in the document go to the browser (or Finder, or ask); nothing else loads in here
        if navigationAction.targetFrame?.isMainFrame ?? true { openLink(u) }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url { openLink(u) }
        return nil
    }
}

// MARK: - The built-in renderer's pages

private let margin: CGFloat = 16
private let minZoom = 0.1
private let maxZoom = 8.0

// Memory: a page is one image only while that image stays reasonable. An A4
// page at 800% on a Retina screen would be 513 MB, and a long `height: auto`
// page gigabytes, so bigger pages get a soft image of the whole page plus
// sharp tiles for the part on or near the screen.
/// Pixels a page may have and still render as one image (64 MB of RGBA).
private let wholePageBudget = 16 << 20
/// Longest side of any image (larger ones exceed what the GPU takes as one texture).
private let maxImageSide = 8192
/// Pixels of the soft whole-page image under the tiles.
private let baseBudget = 4 << 20
/// Side of a tile, in pixels.
private let tileSize = 512

/// The render requests still worth doing. The worker checks it before each
/// render, so requests for pages scrolled away (or for a zoom already left
/// behind) are dropped instead of piling up.
private final class WantedKeys: @unchecked Sendable {
    private var keys = Set<String>()
    private let lock = NSLock()

    func set(_ k: Set<String>) {
        lock.lock()
        keys = k
        lock.unlock()
    }

    func contains(_ k: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys.contains(k)
    }
}

/// One tile of a page too big for one image. Clicks go through to the page.
private final class TileView: NSView {
    init(image: CGImage, frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.contents = image
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Owns the renderer; only touched on its serial queue.
private final class RenderWorker {
    let queue = DispatchQueue(label: "plars.render", qos: .userInitiated)
    private var renderer: Renderer?

    func with<T>(_ f: @escaping (Renderer) -> T, done: @escaping (T) -> Void) {
        queue.async {
            if self.renderer == nil { self.renderer = Renderer() }
            guard let r = self.renderer else { return }
            let v = f(r)
            DispatchQueue.main.async { done(v) }
        }
    }
}

/// One page: its image on a white sheet.
private final class PageSheet: NSView {
    var info: PageInfo
    /// (page hash, pixel per pt) of the image on screen
    var shown: (String, Double)?
    var onClick: (CGPoint) -> Void = { _ in }

    init(info: PageInfo) {
        self.info = info
        super.init(frame: .zero)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.3
        layer?.shadowRadius = 3
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.contentsGravity = .resize
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    func setImage(_ image: CGImage?) {
        layer?.contents = image
        imagePixels = image.map { $0.width * $0.height } ?? 0
    }

    /// Pixels of the whole-page image (for the smoke test).
    private(set) var imagePixels = 0

    // Tiles, when the page is too big for one image: by "row,column", with
    // the page hash each was rendered from, all at `tilePPT`.
    private var tiles: [String: (view: TileView, hash: String)] = [:]
    var tilePPT: Double?
    var tileCount: Int { tiles.count }

    func tileHash(_ key: String) -> String? { tiles[key]?.hash }

    func setTile(_ key: String, hash: String, image: CGImage, frame: NSRect) {
        tiles[key]?.view.removeFromSuperview()
        let v = TileView(image: image, frame: frame)
        // under any flash marks, over the soft whole-page image
        addSubview(v, positioned: .below, relativeTo: nil)
        tiles[key] = (v, hash)
    }

    func dropTiles(except keep: Set<String>) {
        for (k, t) in tiles where !keep.contains(k) {
            t.view.removeFromSuperview()
            tiles[k] = nil
        }
    }

    func clearTiles() {
        dropTiles(except: [])
        tilePPT = nil
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard event.clickCount == 1 else { return }
        onClick(convert(event.locationInWindow, from: nil))
    }
}

/// The scroll view of the pages: ⌘/⌃-scroll and pinch zoom.
private final class PagesScrollView: NSScrollView {
    var onZoom: (Double) -> Void = { _ in }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.control) {
            let dy = Double(e.scrollingDeltaY)
            onZoom(e.hasPreciseScrollingDeltas ? pow(1.01, dy) : pow(1.1, dy))
            return
        }
        super.scrollWheel(with: e)
    }

    override func magnify(with e: NSEvent) {
        onZoom(1 + Double(e.magnification))
    }
}

/// A scrollable column of page images rendered by the built-in renderer.
/// Pages are laid out at their final size as soon as a compile finishes, but
/// only the ones on or near the screen are rasterized, at the current zoom
/// times the display scale. A changed page keeps showing its old image until
/// the new one arrives, so typing doesn't make the preview flicker.
final class PageView: NSObject {
    let view = NSView()
    /// Zoom buttons for the preview's bar.
    let controls: NSStackView
    private let scroll = PagesScrollView()
    private let column = FlippedView()
    private let errorBar = NSVisualEffectView()
    private let errorLabel = label("", size: 12, wraps: true, selectable: true)
    private let zoomButton: NSButton
    private var slots: [PageSheet] = []
    /// nil fits the page width to the pane.
    private var zoom: Double?
    /// Logical pixels per pt currently laid out.
    private(set) var scale: Double = 1
    private let worker = RenderWorker()
    private var pending = Set<String>()
    private let wantedKeys = WantedKeys()
    private var updateQueued = false
    private var lastCompile: (String, String, [String: String])?
    private var compiling = false
    private var queuedCompile: (String, String, [String: String])?
    private var generation = 0
    /// A spot to scroll to once the pages are laid out.
    private var revealSpot: Spot?
    private var inverted = false
    private(set) var compileCount = 0
    private(set) var lastErrors: [String] = []

    /// Click in a page -> `(file, line, column)`.
    var onJump: (String, Int, Int) -> Void = { _, _, _ in }

    override init() {
        let zoomOut = iconButton("minus.magnifyingglass", "Zoom out") {}
        let zoomIn = iconButton("plus.magnifyingglass", "Zoom in") {}
        zoomButton = NSButton(title: "Fit", target: nil, action: nil)
        zoomButton.bezelStyle = .inline
        zoomButton.isBordered = false
        zoomButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        zoomButton.toolTip = "Fit page width"
        zoomButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        controls = hstack([zoomOut, zoomButton, zoomIn], spacing: 0)
        super.init()
        zoomOut.onAction { [weak self] in self?.zoom(by: 1 / 1.2) }
        zoomIn.onAction { [weak self] in self?.zoom(by: 1.2) }
        zoomButton.onAction { [weak self] in self?.setZoom(nil) }

        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08)
        scroll.documentView = column
        scroll.onZoom = { [weak self] f in self?.zoom(by: f) }
        column.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        fill(view, with: scroll)

        errorBar.material = .hudWindow
        errorBar.blendingMode = .withinWindow
        errorBar.state = .active
        errorLabel.textColor = .labelColor
        fill(errorBar, with: errorLabel, insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
        errorBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorBar)
        NSLayoutConstraint.activate([
            errorBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            errorBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        errorBar.isHidden = true

        // overlay scrollers take no width, so "Fit" stays the same whether
        // the system shows scroll bars always or only while scrolling
        scroll.scrollerStyle = .overlay
        scroll.postsFrameChangedNotifications = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSWindow.didChangeBackingPropertiesNotification, object: nil)
    }

    @objc private func resized() { relayout() }
    @objc private func scrolled() { queueUpdate() }

    func setInverted(_ on: Bool) {
        inverted = on
        for s in slots { applyInvert(s) }
    }

    private func applyInvert(_ s: PageSheet) {
        if inverted, let invert = CIFilter(name: "CIColorInvert"), let hue = CIFilter(name: "CIHueAdjust") {
            hue.setValue(Double.pi, forKey: kCIInputAngleKey)
            s.contentFilters = [invert, hue]
        } else {
            s.contentFilters = []
        }
    }

    /// Compile `main` with the given unsaved buffers; the view updates when
    /// the worker is done.
    func compile(root: String, main: String, overlay: [String: String]) {
        lastCompile = (root, main, overlay)
        if compiling {
            queuedCompile = (root, main, overlay) // only the newest matters
            return
        }
        compiling = true
        let gen = generation
        worker.with({ $0.compile(root: root, main: main, overlay: overlay) }) { [weak self] r in
            guard let self else { return }
            self.compiling = false
            if gen == self.generation { self.compiled(r) }
            if let (root, main, overlay) = self.queuedCompile {
                self.queuedCompile = nil
                self.compile(root: root, main: main, overlay: overlay)
            }
        }
    }

    /// Compile again, e.g. after an image changed on disk.
    func recompile() {
        if let (root, main, overlay) = lastCompile { compile(root: root, main: main, overlay: overlay) }
    }

    /// Show where the caret at (line, column) of `path` ends up.
    func syncCursor(path: String, line: Int, column: Int) {
        guard !slots.isEmpty else { return }
        let gen = generation
        worker.with({ $0.cursor(path: path, line: line, column: column) }) { [weak self] spots in
            guard let self, gen == self.generation, let s = spots.first else { return }
            self.reveal(s, flash: true)
        }
    }

    /// Forget the current document, e.g. when previewing another file.
    func clear() {
        generation += 1
        for s in slots { s.removeFromSuperview() }
        slots.removeAll()
        pending.removeAll()
        lastCompile = nil
        queuedCompile = nil
        errorBar.isHidden = true
        lastErrors = []
        layoutColumn()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func compiled(_ r: CompileResult) {
        compileCount += 1
        switch r {
        case let .compiled(pages, _):
            errorBar.isHidden = true
            lastErrors = []
            setPages(pages)
        case let .failed(errors):
            lastErrors = errors
            switch errors.count {
            case 0: errorLabel.stringValue = "Compile error"
            case 1: errorLabel.stringValue = errors[0]
            default: errorLabel.stringValue = "\(errors[0])\n(+\(errors.count - 1) more)"
            }
            errorBar.isHidden = false
        }
    }

    private func setPages(_ pages: [PageInfo]) {
        while slots.count > pages.count { slots.removeLast().removeFromSuperview() }
        for (i, info) in pages.enumerated() {
            if i < slots.count {
                // tiles are placed for the page's size
                if slots[i].info.width != info.width || slots[i].info.height != info.height { slots[i].clearTiles() }
                slots[i].info = info
            } else {
                let s = PageSheet(info: info)
                s.onClick = { [weak self, weak s] p in
                    guard let self, let s, let index = self.slots.firstIndex(where: { $0 === s }) else { return }
                    self.click(page: index, x: Double(p.x) / self.scale, y: Double(p.y) / self.scale)
                }
                applyInvert(s)
                column.addSubview(s)
                slots.append(s)
            }
        }
        pending.removeAll()
        relayout()
    }

    private func click(page: Int, x: Double, y: Double) {
        let gen = generation
        worker.with({ $0.click(page: page, x: x, y: y) }) { [weak self] jump in
            guard let self, gen == self.generation else { return }
            switch jump {
            case let .source(path, line, column): self.onJump(path, line, column)
            case let .url(u): if let url = URL(string: u) { openLink(url) }
            case let .spot(s): self.reveal(s, flash: true)
            case .none: break
            }
        }
    }

    private func setZoom(_ z: Double?) {
        // keep the middle of the view in place
        let visible = scroll.contentView.bounds
        let anchor = (Double(visible.minY) + Double(visible.height) / 2) / scale
        zoom = z.map { min(max($0, minZoom), maxZoom) }
        relayout()
        let s = scale
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let h = Double(self.scroll.contentView.bounds.height)
            self.scrollTo(y: anchor * s - h / 2)
        }
    }

    private func zoom(by factor: Double) { setZoom(scale * factor) }

    /// Size the pages for the current zoom.
    private func relayout() {
        zoomButton.title = zoom.map { String(format: "%.0f%%", $0 * 100) } ?? "Fit"
        let s: Double
        if let z = zoom {
            s = z
        } else {
            // a point less than the width, so rounding never adds a horizontal scroll bar
            let avail = Double(scroll.contentView.bounds.width) - 2 * Double(margin) - 1
            let widest = slots.map(\.info.width).max() ?? 0
            guard avail > 0, widest > 0 else {
                layoutColumn()
                return
            }
            s = min(max(avail / widest, minZoom), maxZoom)
        }
        scale = s
        layoutColumn()
        queueUpdate()
    }

    private func layoutColumn() {
        let visibleWidth = scroll.contentView.bounds.width
        let widest = CGFloat((slots.map(\.info.width).max() ?? 0) * scale)
        let width = max(visibleWidth, widest + 2 * margin)
        var y = margin
        for s in slots {
            let w = CGFloat((s.info.width * scale).rounded()), h = CGFloat((s.info.height * scale).rounded())
            let f = NSRect(x: max(margin, ((width - w) / 2).rounded()), y: y, width: w, height: h)
            if s.frame != f { s.frame = f }
            y += h + margin
        }
        let size = NSSize(width: width, height: max(y, scroll.contentView.bounds.height))
        if column.frame.size != size { column.setFrameSize(size) }
    }

    private var pixelPerPt: Double { scale * Double(view.window?.backingScaleFactor ?? 2) }

    /// Run `update` once the pending layout has happened.
    private func queueUpdate() {
        if updateQueued { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.updateQueued = false
            self?.update()
        }
    }

    /// The resolution of a page's one image: the full one if it fits the
    /// budget, else a lower one (the soft image under the tiles).
    private func imagePixelPerPt(_ info: PageInfo, _ ppt: Double) -> Double {
        let pixels = max(1, info.width * ppt) * max(1, info.height * ppt)
        let side = max(info.width, info.height) * ppt
        if pixels <= Double(wholePageBudget), side <= Double(maxImageSide) { return ppt }
        var f = min(1, (Double(baseBudget) / pixels).squareRoot())
        if side * f > Double(maxImageSide) { f = Double(maxImageSide) / side }
        return ppt * f
    }

    private enum Request {
        case page(Int, Double, String)
        case tile(Int, Double, row: Int, col: Int, String)
        var key: String {
            switch self {
            case let .page(_, _, k), let .tile(_, _, _, _, k): return k
            }
        }
    }

    /// Request images for the pages near the screen; drop far-away ones.
    private func update() {
        if let spot = revealSpot {
            revealSpot = nil
            scrollToSpot(spot)
        }
        let visible = scroll.contentView.bounds
        let height = visible.height
        guard height > 0, view.window != nil else { return }
        let ppt = pixelPerPt
        var wanted: [Request] = []
        var keys = Set<String>()
        for (i, s) in slots.enumerated() {
            let top = s.frame.minY - visible.minY, bottom = s.frame.maxY - visible.minY
            if bottom < -3 * height || top > 4 * height {
                if s.shown != nil {
                    s.setImage(nil)
                    s.shown = nil
                }
                s.clearTiles()
                continue
            }
            guard bottom > -height && top < 2 * height else { continue }
            let imagePPT = imagePixelPerPt(s.info, ppt)
            let key = "\(i)@\(imagePPT)"
            keys.insert(key)
            if s.shown?.0 != s.info.hash || s.shown?.1 != imagePPT { wanted.append(.page(i, imagePPT, key)) }
            guard imagePPT < ppt else {
                s.clearTiles()
                continue
            }
            // sharp tiles over the part of the page near the screen
            if s.tilePPT != ppt {
                s.clearTiles()
                s.tilePPT = ppt
            }
            let pxw = Int((s.info.width * ppt).rounded()), pxh = Int((s.info.height * ppt).rounded())
            let near = visible.insetBy(dx: -visible.width / 2, dy: -height / 2).intersection(s.frame)
            var keep = Set<String>()
            if !near.isNull, near.width > 0, near.height > 0, s.frame.width > 0, s.frame.height > 0, pxw > 0, pxh > 0 {
                // from the sheet's points to the page's pixels
                let sx = Double(pxw) / Double(s.frame.width), sy = Double(pxh) / Double(s.frame.height)
                let local = near.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY)
                let c0 = max(0, Int(Double(local.minX) * sx) / tileSize)
                let c1 = min((pxw - 1) / tileSize, Int(Double(local.maxX) * sx) / tileSize)
                let r0 = max(0, Int(Double(local.minY) * sy) / tileSize)
                let r1 = min((pxh - 1) / tileSize, Int(Double(local.maxY) * sy) / tileSize)
                if c0 <= c1, r0 <= r1 {
                    for r in r0...r1 {
                        for c in c0...c1 {
                            let tk = "\(r),\(c)"
                            keep.insert(tk)
                            let key = "\(i)@\(ppt)#\(tk)"
                            keys.insert(key)
                            if s.tileHash(tk) != s.info.hash { wanted.append(.tile(i, ppt, row: r, col: c, key)) }
                        }
                    }
                }
            }
            s.dropTiles(except: keep)
        }
        wantedKeys.set(keys)
        let gen = generation
        let still = wantedKeys
        for req in wanted where pending.insert(req.key).inserted {
            switch req {
            case let .page(page, p, key):
                worker.with({ r -> (Bitmap?, String) in
                    guard still.contains(key) else { return (nil, "") }
                    return (r.render(page: page, pixelPerPt: p), r.pageHash(page))
                }) { [weak self] result in
                    guard let self else { return }
                    self.pending.remove(key)
                    guard gen == self.generation, page < self.slots.count, let bitmap = result.0 else { return }
                    let slot = self.slots[page]
                    // outdated?
                    guard slot.info.hash == result.1, p == self.imagePixelPerPt(slot.info, self.pixelPerPt),
                          let image = cgImage(bitmap) else { return }
                    slot.setImage(image)
                    slot.shown = (result.1, p)
                }
            case let .tile(page, p, row, col, key):
                guard page < slots.count else {
                    pending.remove(key)
                    continue
                }
                let info = slots[page].info
                let pxw = Int((info.width * p).rounded()), pxh = Int((info.height * p).rounded())
                let x = col * tileSize, y = row * tileSize
                let w = min(tileSize, pxw - x), h = min(tileSize, pxh - y)
                guard w > 0, h > 0 else {
                    pending.remove(key)
                    continue
                }
                worker.with({ r -> (Bitmap?, String) in
                    guard still.contains(key) else { return (nil, "") }
                    return (r.renderRegion(page: page, pixelPerPt: p, x: x, y: y, width: w, height: h), r.pageHash(page))
                }) { [weak self] result in
                    guard let self else { return }
                    self.pending.remove(key)
                    guard gen == self.generation, page < self.slots.count, let bitmap = result.0 else { return }
                    let slot = self.slots[page]
                    guard slot.info.hash == result.1, slot.tilePPT == p, p == self.pixelPerPt,
                          let image = cgImage(bitmap) else { return }
                    // placed by fractions of the sheet, so the tiles cover it exactly
                    let b = slot.bounds
                    let fx = b.width / CGFloat(pxw), fy = b.height / CGFloat(pxh)
                    let frame = NSRect(x: CGFloat(x) * fx, y: CGFloat(y) * fy, width: CGFloat(w) * fx, height: CGFloat(h) * fy)
                    slot.setTile("\(row),\(col)", hash: result.1, image: image, frame: frame)
                }
            }
        }
    }

    /// Scroll `spot` into view (if it isn't already) and maybe flash it.
    private func reveal(_ spot: Spot, flash: Bool) {
        if flash { self.flash(spot) }
        revealSpot = spot
        queueUpdate()
    }

    private func scrollToSpot(_ spot: Spot) {
        guard spot.page < slots.count else { return }
        let f = slots[spot.page].frame
        let visible = scroll.contentView.bounds
        let top = Double(f.minY - visible.minY) + spot.y * scale
        let bottom = Double(f.minY - visible.minY) + (spot.y + spot.h) * scale
        if top < 0 || bottom > Double(visible.height) {
            scrollTo(y: Double(visible.minY) + top - Double(visible.height) / 3)
        }
    }

    private func scrollTo(y: Double) {
        let clip = scroll.contentView
        let maxY = max(0, column.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, CGFloat(y)), maxY)))
        scroll.reflectScrolledClipView(clip)
    }

    private func flash(_ spot: Spot) {
        guard spot.page < slots.count else { return }
        let slot = slots[spot.page]
        let pad: CGFloat = 2
        let s = CGFloat(scale)
        let mark = NSView(frame: NSRect(x: max(0, CGFloat(spot.x) * s - pad), y: max(0, CGFloat(spot.y) * s - pad),
                                        width: CGFloat(spot.w) * s + 2 * pad, height: CGFloat(spot.h) * s + 2 * pad))
        mark.wantsLayer = true
        mark.layer?.cornerRadius = 3
        mark.layer?.backgroundColor = NSColor(hex: 0xffc400, alpha: 0.38).cgColor
        mark.layer?.borderColor = NSColor(hex: 0xffc400, alpha: 0.55).cgColor
        mark.layer?.borderWidth = 2
        slot.addSubview(mark)
        after(0.7) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.5
                mark.animator().alphaValue = 0
            }, completionHandler: { mark.removeFromSuperview() })
        }
    }

    // for the smoke test
    var pageCount: Int { slots.count }
    var renderedCount: Int { slots.filter { $0.shown != nil }.count }
    var tileCount: Int { slots.reduce(0) { $0 + $1.tileCount } }
    var largestImagePixels: Int { slots.map(\.imagePixels).max() ?? 0 }
    /// Width in pt of the widest page.
    var widestPage: Double { slots.map(\.info.width).max() ?? 0 }
    var errorText: String? { errorBar.isHidden ? nil : errorLabel.stringValue }
    var zoomTitle: String { zoomButton.title }
    func zoomForTest(_ factor: Double?) { if let f = factor { zoom(by: f) } else { setZoom(nil) } }
}

/// A premultiplied RGBA bitmap as a CGImage.
private func cgImage(_ b: Bitmap) -> CGImage? {
    guard b.width > 0, b.height > 0, let provider = CGDataProvider(data: b.rgba as CFData) else { return nil }
    return CGImage(width: b.width, height: b.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: b.width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

/// Injected into tinymist's preview page. When the editor makes the preview
/// jump, tinymist drops a `.typst-jump-ripple` at the target; this finds the
/// rendered text under it and flashes a highlight over that element.
private let jumpHighlightJS = #"""
(() => {
  const style = document.createElement('style');
  style.textContent = `
    .plars-jump-flash {
      position: absolute; pointer-events: none; z-index: 10;
      border-radius: 3px; background: rgba(255, 196, 0, 0.38);
      box-shadow: 0 0 0 2px rgba(255, 196, 0, 0.55);
      transition: opacity 0.5s ease-out 0.7s;
    }
    .plars-jump-flash.fade { opacity: 0; }`;
  document.head.appendChild(style);

  // the text element containing (x, y), else the nearest one on that line
  function target(x, y) {
    let best = null, bestScore = Infinity;
    for (const el of document.querySelectorAll('.typst-text')) {
      const r = el.getBoundingClientRect();
      if (!r.width || !r.height) continue;
      const dx = Math.max(r.left - x, 0, x - r.right);
      const dy = Math.max(r.top - y, 0, y - r.bottom);
      const score = dy * 4 + dx + (dx === 0 && dy === 0 ? -1e6 + r.width * r.height * 1e-3 : 0);
      if (score < bestScore) { best = r; bestScore = score; }
    }
    return bestScore < 200 ? best : null;
  }

  function flash(ripple) {
    // the ripple lives in the preview's scroll container; anchor the flash
    // there too so it moves with tinymist's smooth scroll
    const parent = ripple.parentElement;
    if (parent && getComputedStyle(parent).position === 'static') parent.style.position = 'relative';
    const p = ripple.getBoundingClientRect();
    const r = target(p.left, p.top);
    if (!r || !parent) return;
    const base = parent.getBoundingClientRect();
    const pad = 2;
    const box = document.createElement('div');
    box.className = 'plars-jump-flash';
    box.style.left = (r.left - base.left + parent.scrollLeft - pad) + 'px';
    box.style.top = (r.top - base.top + parent.scrollTop - pad) + 'px';
    box.style.width = (r.width + 2 * pad) + 'px';
    box.style.height = (r.height + 2 * pad) + 'px';
    document.querySelectorAll('.plars-jump-flash').forEach(e => e.remove());
    parent.appendChild(box);
    requestAnimationFrame(() => requestAnimationFrame(() => box.classList.add('fade')));
    box.addEventListener('transitionend', () => box.remove());
  }

  new MutationObserver(records => {
    for (const rec of records)
      for (const n of rec.addedNodes)
        if (n.classList && n.classList.contains('typst-jump-ripple')) flash(n);
  }).observe(document.documentElement, { childList: true, subtree: true });
})();
"""#
