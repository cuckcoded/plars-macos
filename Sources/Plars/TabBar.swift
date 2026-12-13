import AppKit

/// The open files as tabs: click to switch, × or a middle click to close,
/// drag to reorder. A dot marks unsaved changes.
final class TabBar: NSView {
    struct Tab: Equatable {
        var title: String
        var tooltip: String
        var modified: Bool
    }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?
    private(set) var tabs: [Tab] = []
    private(set) var selected: Int?
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private var items: [TabItem] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 0
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        ])
        scroll.documentView = doc
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        scroll.horizontalScrollElasticity = .allowed
        fill(self, with: scroll)
        doc.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    override var isFlipped: Bool { false }

    func setTabs(_ t: [Tab], selected sel: Int?) {
        let changed = t != tabs
        tabs = t
        selected = sel
        if changed || items.count != t.count {
            for v in items { v.removeFromSuperview() }
            items = t.enumerated().map { i, tab in
                let item = TabItem(bar: self, index: i)
                item.set(tab)
                stack.addArrangedSubview(item)
                return item
            }
        }
        for (i, item) in items.enumerated() { item.isSelected = i == sel }
        if let sel, sel < items.count {
            let item = items[sel]
            DispatchQueue.main.async { if item.superview != nil { item.scrollToVisible(item.bounds) } }
        }
    }

    fileprivate func clicked(_ i: Int) { onSelect?(i) }
    fileprivate func closeClicked(_ i: Int) { onClose?(i) }

    /// Where a tab dragged to x (in the bar) should go.
    fileprivate func dropIndex(for x: CGFloat) -> Int {
        for (i, item) in items.enumerated() {
            let f = item.convert(item.bounds, to: self)
            if x < f.midX { return i }
        }
        return max(0, items.count - 1)
    }

    fileprivate func moved(from: Int, to: Int) {
        if from != to { onMove?(from, to) }
    }

    var titles: [String] { tabs.map(\.title) }
}

private final class TabItem: NSView {
    unowned let bar: TabBar
    let index: Int
    private let title = NSTextField(labelWithString: "")
    private let close = NSButton()
    private var hovering = false { didSet { update() } }
    private var modified = false
    private var tracking: NSTrackingArea?
    var isSelected = false { didSet { update(); needsDisplay = true } }

    init(bar: TabBar, index: Int) {
        self.bar = bar
        self.index = index
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 12)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.bezelStyle = .inline
        close.isBordered = false
        close.imagePosition = .imageOnly
        close.setButtonType(.momentaryChange)
        close.target = self
        close.action = #selector(closeTapped)
        close.toolTip = "Close"
        let row = hstack([title, close], spacing: 4)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 6)
        fill(self, with: row)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        close.widthAnchor.constraint(equalToConstant: 16).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ tab: TabBar.Tab) {
        title.stringValue = tab.title
        toolTip = tab.tooltip
        modified = tab.modified
        setAccessibilityLabel(tab.title + (tab.modified ? ", modified" : ""))
        update()
    }

    private func update() {
        title.textColor = isSelected ? .labelColor : .secondaryLabelColor
        if modified && !hovering {
            close.image = symbol("circle.fill", "Modified", size: 7)
            close.contentTintColor = .secondaryLabelColor
        } else {
            close.image = symbol("xmark", "Close", size: 9, weight: .semibold)
            close.contentTintColor = .secondaryLabelColor
        }
        close.alphaValue = (isSelected || hovering || modified) ? 1 : 0
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected {
            NSColor.textBackgroundColor.setFill()
            bounds.fill()
            NSColor.controlAccentColor.setFill()
            NSRect(x: 0, y: bounds.height - 2, width: bounds.width, height: 2).fill()
        } else if hovering {
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            bounds.fill()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.width - 1, y: 6, width: 1, height: bounds.height - 12).fill()
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    @objc private func closeTapped() { bar.closeClicked(index) }

    override func mouseDown(with event: NSEvent) {
        bar.clicked(index)
        guard let window else { return }
        let start = event.locationInWindow
        var dragging = false
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if e.type == .leftMouseUp {
                if dragging {
                    let x = bar.convert(e.locationInWindow, from: nil).x
                    bar.moved(from: index, to: bar.dropIndex(for: x))
                }
                break
            }
            if abs(e.locationInWindow.x - start.x) > 6 { dragging = true }
            if dragging { NSCursor.closedHand.set() }
        }
        NSCursor.arrow.set()
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { bar.closeClicked(index) }
    }
}
