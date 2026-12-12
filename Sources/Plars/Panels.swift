import AppKit
import PlarsKit

// MARK: - problems

/// Every diagnostic tinymist reported, by file; click one to go there.
final class ProblemsPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    private let table = NSTableView()
    private let empty = dimLabel("No problems — the document compiles cleanly.", size: NSFont.systemFontSize)
    private var byPath: [String: [JSON]] = [:]
    private(set) var problems: [Problem] = []
    var projectRoot: String?
    private let onJump: (String, Int, Int) -> Void

    init(onJump: @escaping (String, Int, Int) -> Void) {
        self.onJump = onJump
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("p")))
        table.headerView = nil
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.rowHeight = 22
        let sv = scroller(table)
        fill(view, with: sv)
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
        ])
    }

    func set(uri: String, diagnostics: [JSON]) {
        let path = Paths.path(fromURI: uri) ?? uri
        if diagnostics.isEmpty { byPath.removeValue(forKey: path) } else { byPath[path] = diagnostics }
        rebuild()
    }

    func clear() {
        byPath.removeAll()
        rebuild()
    }

    func counts() -> (Int, Int) { Problem.counts(byPath) }

    private func rebuild() {
        problems = Problem.sorted(byPath)
        empty.isHidden = !problems.isEmpty
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { problems.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let p = problems[row]
        let icon = NSImageView(image: symbol(p.isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill", p.isError ? "Error" : "Warning") ?? NSImage())
        icon.contentTintColor = p.isError ? .systemRed : .systemOrange
        let msg = NSTextField(labelWithString: p.message.components(separatedBy: "\n").first ?? "")
        msg.lineBreakMode = .byTruncatingTail
        msg.toolTip = p.message
        msg.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let loc = dimLabel("\(Paths.relative(p.path, to: projectRoot)):\(p.line + 1):\(p.character + 1)", size: 11)
        loc.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        loc.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = hstack([icon, msg, spacer(), loc], spacing: 8)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        return row
    }

    @objc private func clicked() {
        let r = table.clickedRow
        guard r >= 0, r < problems.count else { return }
        onJump(problems[r].path, problems[r].line, problems[r].character)
    }
}

// MARK: - tinymist log

/// tinymist's stderr and Plars's own notes, filterable; the last 5000 lines.
final class LogPanel: NSObject, NSSearchFieldDelegate {
    static let maxLines = 5000
    let view = NSView()
    private let text = NSTextView()
    private let scroll = NSScrollView()
    private let filter = NSSearchField()
    private(set) var lines: [String] = []

    override init() {
        super.init()
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.textContainerInset = NSSize(width: 6, height: 4)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        filter.placeholderString = "Filter…"
        filter.delegate = self
        let clear = iconButton("trash", "Clear") { [weak self] in
            self?.lines.removeAll()
            self?.refilter()
        }
        let bar = hstack([filter, clear], spacing: 6)
        bar.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        filter.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let col = NSStackView(views: [bar, scroll])
        col.orientation = .vertical
        col.spacing = 0
        col.alignment = .leading
        for v in [bar, scroll] { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        fill(view, with: col)
    }

    func controlTextDidChange(_ obj: Notification) { refilter() }

    func append(_ line: String) {
        lines.append(line)
        if lines.count > LogPanel.maxLines {
            lines.removeFirst(lines.count - LogPanel.maxLines)
            refilter()
            return
        }
        let f = filter.stringValue.lowercased()
        if !f.isEmpty && !line.lowercased().contains(f) { return }
        let clip = scroll.contentView
        let atBottom = clip.bounds.maxY >= text.frame.height - 20
        text.textStorage?.append(NSAttributedString(string: line + "\n", attributes: [.font: text.font!, .foregroundColor: NSColor.textColor]))
        if atBottom { text.scrollToEndOfDocument(nil) }
    }

    private func refilter() {
        let f = filter.stringValue.lowercased()
        var s = lines.filter { f.isEmpty || $0.lowercased().contains(f) }.joined(separator: "\n")
        if !s.isEmpty { s += "\n" }
        text.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: [.font: text.font!, .foregroundColor: NSColor.textColor]))
    }

    var contents: String { text.string }
}
