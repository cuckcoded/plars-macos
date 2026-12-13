import AppKit
import PlarsKit

// Small AppKit helpers shared by the windows and panels.

/// A target for closure-based actions; kept alive by the control it serves.
final class ClosureTarget: NSObject {
    let f: (Any?) -> Void
    init(_ f: @escaping (Any?) -> Void) { self.f = f }
    @objc func fire(_ sender: Any?) { f(sender) }
}

private var closureKey: UInt8 = 0

extension NSControl {
    /// Run `f` when the control sends its action.
    func onAction(_ f: @escaping () -> Void) {
        let t = ClosureTarget { _ in f() }
        objc_setAssociatedObject(self, &closureKey, t, .OBJC_ASSOCIATION_RETAIN)
        target = t
        action = #selector(ClosureTarget.fire(_:))
    }
}

extension NSMenuItem {
    convenience init(_ title: String, key: String = "", _ f: @escaping () -> Void) {
        self.init(title: title, action: #selector(ClosureTarget.fire(_:)), keyEquivalent: key)
        let t = ClosureTarget { _ in f() }
        objc_setAssociatedObject(self, &closureKey, t, .OBJC_ASSOCIATION_RETAIN)
        target = t
    }
}

func symbol(_ name: String, _ description: String = "", size: CGFloat = 0, weight: NSFont.Weight = .regular) -> NSImage? {
    let img = NSImage(systemSymbolName: name, accessibilityDescription: description.isEmpty ? nil : description)
    if size > 0 {
        return img?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
    }
    return img
}

func label(_ text: String, size: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor, wraps: Bool = false, selectable: Bool = false) -> NSTextField {
    let l = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.isSelectable = selectable
    if !wraps { l.lineBreakMode = .byTruncatingTail }
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

func dimLabel(_ text: String, size: CGFloat = NSFont.smallSystemFontSize) -> NSTextField {
    label(text, size: size, color: .secondaryLabelColor)
}

func button(_ title: String, _ f: @escaping () -> Void) -> NSButton {
    let b = NSButton(title: title, target: nil, action: nil)
    b.bezelStyle = .rounded
    b.onAction(f)
    return b
}

/// A borderless icon button, like the flat buttons of a GTK header bar.
func iconButton(_ name: String, _ tip: String, _ f: @escaping () -> Void) -> NSButton {
    let b = NSButton(image: symbol(name, tip) ?? NSImage(), target: nil, action: nil)
    b.bezelStyle = .texturedRounded
    b.isBordered = false
    b.toolTip = tip
    b.imagePosition = .imageOnly
    b.setButtonType(.momentaryPushIn)
    b.onAction(f)
    b.widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
    return b
}

/// An icon toggle; `f` gets the new state.
func toggleButton(_ name: String, _ tip: String, on: Bool = false, _ f: @escaping (Bool) -> Void) -> NSButton {
    let b = NSButton(image: symbol(name, tip) ?? NSImage(), target: nil, action: nil)
    b.setButtonType(.pushOnPushOff)
    b.bezelStyle = .texturedRounded
    b.isBordered = true
    b.showsBorderOnlyWhileMouseInside = true
    b.toolTip = tip
    b.imagePosition = .imageOnly
    b.state = on ? .on : .off
    b.onAction { [weak b] in f(b?.state == .on) }
    return b
}

func checkbox(_ title: String, on: Bool, _ f: @escaping (Bool) -> Void) -> NSButton {
    let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
    b.state = on ? .on : .off
    b.onAction { [weak b] in f(b?.state == .on) }
    return b
}

func hstack(_ views: [NSView], spacing: CGFloat = 6, align: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .horizontal
    s.spacing = spacing
    s.alignment = align
    return s
}

func vstack(_ views: [NSView], spacing: CGFloat = 6, align: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .vertical
    s.spacing = spacing
    s.alignment = align
    return s
}

func spacer() -> NSView {
    let v = NSView()
    v.setContentHuggingPriority(.init(1), for: .horizontal)
    v.setContentHuggingPriority(.init(1), for: .vertical)
    v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return v
}

func separator() -> NSBox {
    let b = NSBox()
    b.boxType = .separator
    return b
}

/// A view with a top-left origin.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Pin `child` to all edges of `parent`.
func fill(_ parent: NSView, with child: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
    ])
}

/// A scroll view around `doc`, which fills its width.
func scroller(_ doc: NSView, horizontal: Bool = false) -> NSScrollView {
    let sv = NSScrollView()
    sv.hasVerticalScroller = true
    sv.hasHorizontalScroller = horizontal
    sv.autohidesScrollers = true
    sv.drawsBackground = false
    sv.documentView = doc
    return sv
}

/// A placeholder like libadwaita's status page: icon, title, description.
final class StatusPage: NSView {
    let icon = NSImageView()
    let title = label("", size: 20, weight: .bold)
    let detail = label("", size: 13, color: .secondaryLabelColor, wraps: true)
    let extra = NSStackView()

    init(icon name: String, title: String, detail: String) {
        super.init(frame: .zero)
        icon.image = symbol(name, title, size: 56, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        self.title.stringValue = title
        self.title.alignment = .center
        self.detail.stringValue = detail
        self.detail.alignment = .center
        self.detail.preferredMaxLayoutWidth = 360
        extra.orientation = .vertical
        extra.spacing = 12
        extra.alignment = .centerX
        let col = vstack([icon, self.title, self.detail, extra], spacing: 10, align: .centerX)
        col.setCustomSpacing(18, after: self.detail)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.centerXAnchor.constraint(equalTo: centerXAnchor),
            col.centerYAnchor.constraint(equalTo: centerYAnchor),
            col.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            col.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            self.detail.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(title: String, detail: String) {
        self.title.stringValue = title
        self.detail.stringValue = detail
    }
}

/// Messages that show for a few seconds at the bottom of a window, with an
/// optional button (libadwaita's toasts).
final class ToastOverlay {
    private weak var host: NSView?
    private var current: NSView?
    private var queue: [(String, String?, (() -> Void)?, TimeInterval)] = []
    private var timer: Timer?

    init(host: NSView) { self.host = host }

    func show(_ text: String, button: String? = nil, timeout: TimeInterval = 4, action: (() -> Void)? = nil) {
        queue.append((text, button, action, timeout))
        if current == nil { next() }
    }

    private func next() {
        guard let host, !queue.isEmpty else { return }
        let (text, title, action, timeout) = queue.removeFirst()
        let box = NSVisualEffectView()
        box.material = .hudWindow
        box.blendingMode = .withinWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        let l = label(text, size: 13)
        l.lineBreakMode = .byTruncatingMiddle
        var views: [NSView] = [l]
        if let title {
            let b = button(title) { [weak self] in
                action?()
                self?.dismiss()
            }
            b.bezelStyle = .inline
            views.append(b)
        }
        let close = iconButton("xmark", "Dismiss") { [weak self] in self?.dismiss() }
        views.append(close)
        let row = hstack(views, spacing: 10)
        fill(box, with: row, insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 8))
        box.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(box)
        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            box.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -44),
            box.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -40),
        ])
        current = box
        timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in self?.dismiss() }
    }

    func dismiss() {
        timer?.invalidate()
        current?.removeFromSuperview()
        current = nil
        DispatchQueue.main.async { [weak self] in self?.next() }
    }

    var visibleText: String? {
        (current?.subviews.first as? NSStackView)?.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }.first
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

/// Run `f` on the main queue after `delay` seconds.
func after(_ delay: TimeInterval, _ f: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: f)
}

/// Ask for a line of text (a name, a line number).
func askText(_ window: NSWindow?, title: String, message: String = "", initial: String = "", ok: String = "OK",
             selectStem: Bool = false, _ done: @escaping (String) -> Void) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: ok)
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(string: initial)
    field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    let finish = { (r: NSApplication.ModalResponse) in
        let t = field.stringValue.trimmingCharacters(in: .whitespaces)
        if r == .alertFirstButtonReturn, !t.isEmpty { done(t) }
    }
    if let window {
        alert.beginSheetModal(for: window, completionHandler: finish)
    } else {
        finish(alert.runModal())
    }
    DispatchQueue.main.async {
        if selectStem, let editor = field.currentEditor() {
            let stem = (initial as NSString).deletingPathExtension
            editor.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        }
    }
}

/// Ask a yes/no question; `done(true)` for the first button.
func confirm(_ window: NSWindow?, title: String, message: String, ok: String, destructive: Bool = false,
             _ done: @escaping (Bool) -> Void) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    let b = alert.addButton(withTitle: ok)
    if destructive { b.hasDestructiveAction = true }
    alert.addButton(withTitle: "Cancel")
    if let window {
        alert.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) }
    } else {
        done(alert.runModal() == .alertFirstButtonReturn)
    }
}

/// Open a URL or file with the system.
/// Opens something the user chose themselves: a file from the file tree, an
/// export, Plars's own website.
func openExternally(_ url: URL) {
    NSWorkspace.shared.open(url)
}

/// Opens a link that came from content (a document, a package, the docs,
/// tinymist): web and mail links open, a file is shown in Finder rather
/// than launched, another app's link asks first, the rest is ignored.
func openLink(_ url: URL) {
    switch LinkAction.of(url) {
    case .open:
        NSWorkspace.shared.open(url)
    case .reveal:
        NSWorkspace.shared.activateFileViewerSelecting([url])
    case .refuse:
        NSSound.beep()
    case .ask:
        // not from inside a web view's callback
        DispatchQueue.main.async {
            let app = NSWorkspace.shared.urlForApplication(toOpen: url).map { FileManager.default.displayName(atPath: $0.path) }
            let alert = NSAlert()
            alert.messageText = app.map { "Open this link in \($0)?" } ?? "Open this link in another app?"
            let text = url.absoluteString
            alert.informativeText = text.count > 300 ? String(text.prefix(300)) + "…" : text
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open")
            if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        }
    }
}

/// A split view that places its dividers at fractions of its size the
/// first time it is laid out at a real size (a panel built while hidden has
/// no size yet).
final class ProportionalSplitView: NSSplitView {
    var fractions: [CGFloat] = []
    private var placed = false

    override func layout() {
        super.layout()
        let size = isVertical ? bounds.width : bounds.height
        guard !placed, size > 100, !fractions.isEmpty else { return }
        placed = true
        for (i, f) in fractions.enumerated() where i < arrangedSubviews.count - 1 {
            setPosition((size * f).rounded(), ofDividerAt: i)
        }
    }
}
