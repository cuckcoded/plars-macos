import Foundation

/// Find and replace across the project's text files (the sidebar's Search tab).
public enum ProjectSearch {
    public static let extensions: Set<String> = ["typ", "bib", "yml", "yaml", "toml", "txt", "md", "csv", "json", "xml", "svg"]
    public static let maxResults = 2000

    public struct Hit: Equatable {
        public var path: String
        /// 0-based line; columns in UTF-16 units of that line.
        public var line: Int
        public var start: Int
        public var end: Int
        public var before: String
        public var match: String
        public var after: String
    }

    public struct FileHits: Equatable {
        public var path: String
        public var hits: [Hit]
    }

    public struct Result: Equatable {
        public var files: [FileHits] = []
        public var total = 0
        public var truncated = false
        public var summary: String {
            let plural = { (n: Int) in n == 1 ? "" : "s" }
            return "\(total) result\(plural(total)) in \(files.count) file\(plural(files.count))\(truncated ? " (truncated)" : "")"
        }
    }

    public struct PatternError: Error, CustomStringConvertible {
        public var description: String
    }

    /// The search pattern: `^` and `$` match at every line.
    public static func pattern(_ text: String, matchCase: Bool, wholeWord: Bool, regex: Bool) throws -> NSRegularExpression? {
        if text.isEmpty { return nil }
        var pat = regex ? text : NSRegularExpression.escapedPattern(for: text)
        if wholeWord { pat = "\\b\(pat)\\b" }
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if !matchCase { opts.insert(.caseInsensitive) }
        do {
            return try NSRegularExpression(pattern: pat, options: opts)
        } catch {
            throw PatternError(description: "Invalid pattern: \(text)")
        }
    }

    /// Files bigger than this aren't searched (a data dump, not a document).
    public static let maxFileSize = 8 << 20

    /// The searchable files under `root`, skipping hidden files and folders, sorted.
    ///
    /// Symlinks are followed only to places inside the project, and each
    /// folder is walked once, so a link back up the tree can't make the walk
    /// endless, nor a link to `~` make it walk the home folder. A file
    /// reached by several paths is listed once (by its first path), so
    /// Replace All never edits it twice.
    public static func files(root: String) -> [String] {
        let realRoot = Paths.canonical(root)
        let inside = { (real: String) in real == realRoot || real.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") }
        var found: [(path: String, real: String)] = []
        var seenDirs: Set<String> = [realRoot]
        var stack = [root]
        let fm = FileManager.default
        while let dir = stack.popLast() {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where !name.hasPrefix(".") {
                let p = Paths.join(dir, name)
                guard let attrs = try? fm.attributesOfItem(atPath: p) else { continue }
                var type = attrs[.type] as? FileAttributeType
                var real = p
                if type == .typeSymbolicLink {
                    real = Paths.canonical(p)
                    guard inside(real), let target = try? fm.attributesOfItem(atPath: real) else { continue }
                    type = target[.type] as? FileAttributeType
                    if type == .typeRegular, let size = target[.size] as? NSNumber, size.intValue > maxFileSize { continue }
                } else if type == .typeDirectory {
                    real = Paths.canonical(p)
                } else if let size = attrs[.size] as? NSNumber, size.intValue > maxFileSize {
                    continue
                }
                if type == .typeDirectory {
                    if seenDirs.insert(real).inserted { stack.append(p) }
                } else if type == .typeRegular, extensions.contains((name as NSString).pathExtension.lowercased()) {
                    found.append((p, real))
                }
            }
        }
        found.sort { $0.path < $1.path }
        var seenFiles = Set<String>()
        var out: [String] = []
        for f in found {
            let key = f.real == f.path ? Paths.canonical(f.path) : f.real
            if seenFiles.insert(key).inserted { out.append(f.path) }
        }
        return out
    }

    /// Search `paths`, reading each through `read` (open documents give their
    /// unsaved text).
    public static func search(_ re: NSRegularExpression, in paths: [String], read: (String) -> String?) -> Result {
        var result = Result()
        outer: for path in paths {
            guard let text = read(path) else { continue }
            var hits: [Hit] = []
            var lineNo = 0
            var stop = false
            (text as NSString).enumerateSubstrings(in: NSRange(location: 0, length: (text as NSString).length), options: [.byLines, .substringNotRequired]) { _, lineRange, _, halt in
                let line = (text as NSString).substring(with: lineRange) as NSString
                for m in re.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
                    if result.total >= maxResults {
                        stop = true
                        halt.pointee = true
                        return
                    }
                    if m.range.length == 0 { continue }
                    result.total += 1
                    var lead = 0
                    while lead < line.length, line.character(at: lead) == 32 || line.character(at: lead) == 9 { lead += 1 }
                    let a = max(lead, m.range.location), b = max(lead, NSMaxRange(m.range))
                    let beforeAll = line.substring(with: NSRange(location: lead, length: a - lead))
                    let after = String(line.substring(from: b).prefix(80))
                    hits.append(Hit(path: path, line: lineNo, start: m.range.location, end: NSMaxRange(m.range),
                                    before: String(beforeAll.suffix(40)), match: line.substring(with: NSRange(location: a, length: b - a)),
                                    after: after))
                }
                lineNo += 1
            }
            if !hits.isEmpty { result.files.append(FileHits(path: path, hits: hits)) }
            if stop {
                result.truncated = true
                break outer
            }
        }
        return result
    }

    /// Replace every match in `text`; `template` is literal unless `regex`
    /// (then `$1` refers to groups).
    /// Empty matches (`x*`, `^`) are skipped, as the search skips them: else
    /// Replace All would insert the replacement between every two characters.
    public static func replace(_ text: String, _ re: NSRegularExpression, with template: String, regex: Bool) -> (String, Int) {
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter { $0.range.length > 0 }
        if matches.isEmpty { return (text, 0) }
        let t = regex ? template : NSRegularExpression.escapedTemplate(for: template)
        var out = ""
        var last = 0
        for m in matches {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += re.replacementString(for: m, in: text, offset: 0, template: t)
            last = NSMaxRange(m.range)
        }
        out += ns.substring(from: last)
        return (out, matches.count)
    }
}

/// Document symbols from tinymist, flattened for the Outline tab.
public struct OutlineItem: Equatable {
    public var name: String
    public var depth: Int
    public var line: Int
    public var character: Int

    public static func flatten(_ symbols: [JSON], depth: Int = 0) -> [OutlineItem] {
        var out: [OutlineItem] = []
        for s in symbols {
            let range = [s["selectionRange"], s["range"], s["location"]["range"]].first { $0 != .null } ?? .null
            out.append(OutlineItem(name: s["name"].str, depth: depth, line: range["start"]["line"].int ?? 0,
                                   character: range["start"]["character"].int ?? 0))
            out += flatten(s["children"].arr, depth: depth + 1)
        }
        return out
    }
}
