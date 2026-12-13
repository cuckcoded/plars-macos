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
        let url = navigationAction.request.url?.absoluteString ?? ""
        let local = "http://127.0.0.1:\(port)"
        if url.hasPrefix("http"), !url.hasPrefix(local), let u = navigationAction.request.url {
            decisionHandler(.cancel)
            openExternally(u)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url { openExternally(u) }
        return nil
    }
}

// MARK: - The built-in renderer's pages

private let margin: CGFloat = 16
private let minZoom = 0.1
private let maxZoom = 8.0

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

    func setImage(_ image: CGImage?) { layer?.contents = image }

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
            case let .url(u): if let url = URL(string: u) { openExternally(url) }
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
        var wanted: [Int] = []
        for (i, s) in slots.enumerated() {
            let top = s.frame.minY - visible.minY, bottom = s.frame.maxY - visible.minY
            if bottom > -height && top < 2 * height {
                if s.shown?.0 != s.info.hash || s.shown?.1 != ppt { wanted.append(i) }
            } else if (bottom < -3 * height || top > 4 * height) && s.shown != nil {
                s.setImage(nil)
                s.shown = nil
            }
        }
        let gen = generation
        for page in wanted {
            let key = "\(page)@\(ppt)"
            if pending.insert(key).inserted {
                worker.with({ r -> (Bitmap?, String) in (r.render(page: page, pixelPerPt: ppt), r.pageHash(page)) }) { [weak self] result in
                    guard let self else { return }
                    self.pending.remove(key)
                    guard gen == self.generation, page < self.slots.count, let bitmap = result.0 else { return }
                    let slot = self.slots[page]
                    // outdated?
                    guard slot.info.hash == result.1, ppt == self.pixelPerPt, let image = cgImage(bitmap) else { return }
                    slot.setImage(image)
                    slot.shown = (result.1, ppt)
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
