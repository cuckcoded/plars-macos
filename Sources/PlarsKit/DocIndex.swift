import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The table of contents of typst.app/docs, read from the site's own
/// navigation and saved for offline use.
public final class DocNode: Hashable {
    public let title: String
    /// Full URL; none for a section heading like "Library".
    public let url: String?
    public let children: [DocNode]

    public init(title: String, url: String?, children: [DocNode] = []) {
        self.title = title
        self.url = url
        self.children = children
    }

    public static func == (a: DocNode, b: DocNode) -> Bool {
        a.title == b.title && a.url == b.url && a.children == b.children
    }

    public func hash(into h: inout Hasher) {
        h.combine(title)
        h.combine(url)
    }
}

public enum DocIndex {
    /// The entries of the docs' navigation (`<nav class="folding">`): nested
    /// `<ul>`s of `<li><a href>`, with plain `<li class="category">` headings.
    public static func parseNav(_ html: String) -> [DocNode] {
        let ns = html as NSString
        let lower = html.lowercased() as NSString
        let start = lower.range(of: "<nav class=\"folding\"")
        if start.location == NSNotFound { return [] }
        let after = NSRange(location: start.location, length: lower.length - start.location)
        let endR = lower.range(of: "</nav>", options: [], range: after)
        let end = endR.location == NSNotFound ? ns.length : endR.location
        let region = NSRange(location: start.location, length: end - start.location)
        let tags = try! NSRegularExpression(pattern: #"<(/?)(ul|li|a)\b([^>]*)>|<[^>]*>|([^<]+)"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
        let href = try! NSRegularExpression(pattern: #"\bhref="([^"]*)""#, options: [.caseInsensitive])

        final class Item {
            var title = ""
            var url: String?
            var children: [DocNode] = []
        }
        var lists: [[DocNode]] = []
        var items: [Item] = []
        var top: [DocNode] = []
        var inA = false
        for m in tags.matches(in: html, range: region) {
            let tagR = m.range(at: 2)
            let closing = m.range(at: 1).location != NSNotFound && m.range(at: 1).length > 0
            let tag = tagR.location != NSNotFound ? ns.substring(with: tagR).lowercased() : nil
            switch (tag, closing) {
            case ("ul"?, false): lists.append([])
            case ("ul"?, true):
                let list = lists.popLast() ?? []
                if let li = items.last {
                    li.children = list
                } else if !list.isEmpty {
                    // the first top-level list holds search results, empty here
                    top = list
                }
            case ("li"?, false): items.append(Item())
            case ("li"?, true):
                if let li = items.popLast(), !lists.isEmpty, !li.title.isEmpty {
                    lists[lists.count - 1].append(DocNode(title: li.title, url: li.url, children: li.children))
                }
            case ("a"?, false):
                inA = true
                let attrs = ns.substring(with: m.range(at: 3))
                if let li = items.last, let h = href.firstMatch(in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length)) {
                    let u = unescape((attrs as NSString).substring(with: h.range(at: 1)))
                    li.url = u.hasPrefix("/") ? "https://typst.app\(u)" : u
                }
            case ("a"?, true): inA = false
            default:
                let textR = m.range(at: 4)
                guard textR.location != NSNotFound else { continue }
                // link text, or the bare text of a heading
                if let li = items.last, li.title.isEmpty, inA || li.url == nil {
                    li.title = unescape(ns.substring(with: textR).trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
        return top
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Pages whose title contains `query`, with the trail of sections above them.
    public static func matches(_ nodes: [DocNode], trail: String = "", query: String) -> [(DocNode, String)] {
        var out: [(DocNode, String)] = []
        for n in nodes {
            if n.url != nil, n.title.lowercased().contains(query) { out.append((n, trail)) }
            let t = trail.isEmpty ? n.title : "\(trail) › \(n.title)"
            out += matches(n.children, trail: t, query: query)
        }
        return out
    }

    /// The contents: the copy saved on disk while it's under a week old (and
    /// `refresh` is false), else the site's, falling back to the saved copy
    /// offline. The note says when the saved copy stands in. Blocks: call it
    /// in the background.
    public static func load(refresh: Bool) -> Result<([DocNode], String?), Universe.UniverseError> {
        let path = Paths.join(Paths.cacheDir, "docs-index.html")
        func saved() -> [DocNode]? {
            guard let d = FileManager.default.contents(atPath: path) else { return nil }
            let n = parseNav(String(decoding: d, as: UTF8.self))
            return n.isEmpty ? nil : n
        }
        let fresh = Paths.modificationDate(path).map { Date().timeIntervalSince($0) < 7 * 24 * 3600 } ?? false
        if fresh && !refresh, let nodes = saved() { return .success((nodes, nil)) }
        let err: String
        switch Net.fetch(Plars.docsURL) {
        case let .success(data):
            let nodes = parseNav(String(decoding: data, as: UTF8.self))
            if !nodes.isEmpty {
                try? Files.writeAtomic(path, data)
                return .success((nodes, nil))
            }
            err = "couldn’t find its table of contents"
        case let .failure(e): err = e.message
        }
        if let nodes = saved() { return .success((nodes, "Showing the list saved earlier: typst.app \(err)")) }
        return .failure(Universe.UniverseError(message: "Couldn’t load the documentation index from typst.app: \(err)"))
    }
}

/// Blocking downloads, for background queues.
public enum Net {
    public static func fetch(_ url: String, timeout: TimeInterval = 30) -> Result<Data, Universe.UniverseError> {
        guard let u = URL(string: url) else { return .failure(.init(message: "bad URL \(url)")) }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.setValue(Plars.userAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var result: Result<Data, Universe.UniverseError> = .failure(.init(message: "no response"))
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err {
                result = .failure(.init(message: err.localizedDescription))
            } else if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                result = .failure(.init(message: http.statusCode == 404 ? "not found (404)" : "HTTP \(http.statusCode)"))
            } else {
                result = .success(data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        return result
    }

    /// The package list: the copy saved on disk while it's under a day old
    /// (and `refresh` is false), else the registry's, falling back to the
    /// saved copy offline.
    public static func loadIndex(refresh: Bool) -> Result<([Universe.Package], String?), Universe.UniverseError> {
        let path = Paths.join(Paths.cacheDir, "universe-index.json")
        let fresh = Paths.modificationDate(path).map { Date().timeIntervalSince($0) < 24 * 3600 } ?? false
        if fresh && !refresh, let d = FileManager.default.contents(atPath: path), let pkgs = try? Universe.parseIndex(d) {
            return .success((pkgs, nil))
        }
        switch fetch("\(Universe.registry)/index.json") {
        case let .success(data):
            do {
                let pkgs = try Universe.parseIndex(data)
                try? Files.writeAtomic(path, data)
                return .success((pkgs, nil))
            } catch {
                return .failure(.init(message: "\(error)"))
            }
        case let .failure(e):
            guard let d = FileManager.default.contents(atPath: path) else {
                return .failure(.init(message: "Couldn’t reach Typst Universe (\(e.message))"))
            }
            do {
                return .success((try Universe.parseIndex(d), "Offline: showing the package list saved earlier (\(e.message))"))
            } catch {
                return .failure(.init(message: "\(error)"))
            }
        }
    }

    /// A thumbnail (kept on disk).
    public static func thumbnail(_ file: String) -> Data? {
        // the name comes from the downloaded index: a plain file name only,
        // so it can't write (or read) outside the thumbnail cache
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard Files.isValidName(file), !file.hasPrefix("."), file.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let path = Paths.join(Paths.join(Paths.cacheDir, "thumbnails"), file)
        if let d = FileManager.default.contents(atPath: path) { return d }
        guard case let .success(d) = fetch("\(Universe.registry)/thumbnails/\(file)") else { return nil }
        try? Files.writeAtomic(path, d)
        return d
    }
}
