import Foundation

/// tinymist's completion items, as the completion popup lists and inserts them.
public struct CompletionItem {
    public var item: JSON
    public init(_ item: JSON) { self.item = item }

    public var label: String { item["label"].str }
    public var filterText: String { (item["filterText"].string ?? item["label"].str).lowercased() }
    public var sortKey: String { item["sortText"].string ?? label }
    public var kind: Int? { item["kind"].int }
    public var isSnippet: Bool { item["insertTextFormat"].int == 2 }

    /// The short text after the label, at most 60 characters.
    public var detail: String {
        let d = item["labelDetails"]["description"].string ?? item["detail"].str
        return d.count > 60 ? String(d.prefix(57)) + "…" : d
    }

    public var documentation: String {
        switch item["documentation"] {
        case let .string(s): return s
        case .object: return item["documentation"]["value"].str
        default: return item["detail"].str
        }
    }

    /// An SF Symbol per LSP CompletionItemKind.
    public var symbolName: String {
        switch kind {
        case 2: return "m.square"
        case 3: return "f.square"
        case 7: return "s.square"
        case 9: return "n.square"
        case 5, 10: return "p.square"
        case 13, 20: return "e.square"
        case 14, 15: return "k.square"
        case 17, 19: return "doc"
        case 21: return "c.square"
        default: return "v.square"
        }
    }

    /// The text to insert and the range (UTF-16, in `text`) it replaces.
    /// `wordStart` is where the typed word began, `cursor` where the caret is
    /// now: text typed while the list was open is replaced too.
    public func insertion(in text: NSString, wordStart: Int, cursor: Int) -> (text: String, range: NSRange) {
        let edit = item["textEdit"]
        var newText: String
        var start: Int, end: Int
        if edit != .null {
            let r = edit["range"] != .null ? edit["range"] : edit["replace"]
            let range = LineIndex(text).range(r)
            newText = edit["newText"].str
            start = range.location
            end = NSMaxRange(range)
        } else {
            newText = item["insertText"].string ?? label
            start = wordStart
            end = cursor
        }
        let idx = LineIndex(text)
        if idx.line(of: cursor) == idx.line(of: end), cursor > end { end = cursor }
        start = min(start, end)
        if !isSnippet { newText = newText.replacingOccurrences(of: "\0", with: "") }
        return (newText, NSRange(location: start, length: end - start))
    }

    /// Items from a completion response, sorted.
    public static func parse(_ result: JSON) -> [CompletionItem] {
        let items = result.isObject ? result["items"].arr : result.arr
        return items.map(CompletionItem.init).enumerated()
            .sorted { $0.element.sortKey == $1.element.sortKey ? $0.offset < $1.offset : $0.element.sortKey < $1.element.sortKey }
            .map(\.element)
    }

    /// Substring matches of the typed word, prefix matches first.
    public static func filter(_ items: [CompletionItem], word: String) -> [CompletionItem] {
        let w = word.lowercased()
        let matching = items.filter { w.isEmpty || $0.filterText.contains(w) }
        return matching.filter { $0.filterText.hasPrefix(w) } + matching.filter { !$0.filterText.hasPrefix(w) }
    }

    /// Characters that open the list as they are typed.
    public static let triggers: Set<Character> = ["#", ".", "@", "<", "(", ":", "/"]

    /// Where the word being completed starts (identifier characters and `-`).
    public static func wordStart(in text: NSString, at p: Int) -> Int {
        var s = p
        while s > 0 {
            let c = text.character(at: s - 1)
            if EditorModel.isWordChar(c) || c == 45 { s -= 1 } else { break }
        }
        return s
    }
}

/// Hover text from a hover response.
public enum Hover {
    public static func contents(_ result: JSON) -> String {
        let c = result["contents"]
        switch c {
        case let .string(s): return s
        case .object: return c["value"].str
        case let .array(a): return a.map { $0.string ?? $0["value"].str }.joined(separator: "\n\n")
        default: return ""
        }
    }
}

/// A problem from tinymist's diagnostics.
public struct Problem: Equatable {
    public var path: String
    public var line: Int
    public var character: Int
    public var endLine: Int
    public var endCharacter: Int
    public var message: String
    public var isError: Bool

    public init(path: String, diagnostic d: JSON) {
        self.path = path
        line = d["range"]["start"]["line"].int ?? 0
        character = d["range"]["start"]["character"].int ?? 0
        endLine = d["range"]["end"]["line"].int ?? line
        endCharacter = d["range"]["end"]["character"].int ?? character
        message = d["message"].str
        isError = (d["severity"].int ?? 1) == 1
    }

    /// By file, then position (diagnostics keyed by file path).
    public static func sorted(_ all: [String: [JSON]]) -> [Problem] {
        all.keys.sorted().flatMap { path in
            all[path]!.map { Problem(path: path, diagnostic: $0) }.enumerated()
                .sorted { ($0.element.line, $0.element.character, $0.offset) < ($1.element.line, $1.element.character, $1.offset) }
                .map(\.element)
        }
    }

    /// (errors, warnings)
    public static func counts(_ all: [String: [JSON]]) -> (Int, Int) {
        let d = all.values.flatMap { $0 }
        let e = d.filter { ($0["severity"].int ?? 1) == 1 }.count
        return (e, d.count - e)
    }

    public static func summary(_ problems: [Problem]) -> String {
        let e = problems.filter(\.isError).count, w = problems.count - e
        if problems.isEmpty { return "No problems" }
        var parts: [String] = []
        if e > 0 { parts.append("\(e) error\(e == 1 ? "" : "s")") }
        if w > 0 { parts.append("\(w) warning\(w == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
