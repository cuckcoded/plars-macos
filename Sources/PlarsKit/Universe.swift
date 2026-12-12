import Foundation

/// Typst Universe: the packages and templates on packages.typst.org, and the
/// packages on this computer.
public enum Universe {
    public static let registry = "https://packages.typst.org/preview"
    /// READMEs come from the registry's source repository, where the relative
    /// images in them resolve too.
    public static let sources = "https://raw.githubusercontent.com/typst/packages/main/packages/preview"
    public static let website = "https://typst.app/universe/package"
    /// As Typst Universe lists them: package categories, then template ones.
    public static let categories: [[String]] = [
        ["components", "visualization", "model", "layout", "text", "languages", "scripting", "integration", "utility", "fun"],
        ["book", "report", "paper", "thesis", "poster", "flyer", "presentation", "cv", "office"],
    ]
    public static let year = 365 * 24 * 3600

    public static let readmeCSS = """
    :root { color-scheme: light dark; }
    body { font: 15px/1.55 -apple-system, system-ui, sans-serif; margin: 24px 32px; max-width: 860px; background: transparent; }
    img, video { max-width: 100%; height: auto; }
    pre { padding: 12px; border-radius: 8px; overflow-x: auto; background: rgba(127,127,127,.12); }
    code { font: 13px ui-monospace, SFMono-Regular, Menlo, monospace; }
    :not(pre) > code { padding: 1px 4px; border-radius: 4px; background: rgba(127,127,127,.15); }
    table { border-collapse: collapse; } td, th { border: 1px solid rgba(127,127,127,.35); padding: 4px 8px; }
    blockquote { margin-left: 0; padding-left: 14px; border-left: 3px solid rgba(127,127,127,.4); opacity: .85; }
    a { color: #3584e4; }
    """

    /// A Typst package version: major.minor.patch.
    public struct Version: Comparable, Hashable, CustomStringConvertible {
        public let major: Int, minor: Int, patch: Int
        public init?(_ s: String) {
            let p = s.split(separator: ".", omittingEmptySubsequences: false)
            guard p.count == 3, let a = Int(p[0]), let b = Int(p[1]), let c = Int(p[2]), a >= 0, b >= 0, c >= 0 else { return nil }
            major = a
            minor = b
            patch = c
        }
        public static func < (x: Version, y: Version) -> Bool { (x.major, x.minor, x.patch) < (y.major, y.minor, y.patch) }
        public var description: String { "\(major).\(minor).\(patch)" }
    }

    /// One release of a package, as the registry index lists it.
    public struct Release {
        public var name: String
        public var version: String
        public var authors: [String]
        public var license: String
        public var description: String
        public var repository: String?
        public var homepage: String?
        public var keywords: [String]
        public var categories: [String]
        public var disciplines: [String]
        public var compiler: String?
        public var template: Bool
        public var updatedAt: Int

        init?(_ v: JSON) {
            guard let name = v["name"].string, let version = v["version"].string else { return nil }
            func strings(_ k: String) -> [String] { v[k].arr.compactMap(\.string) }
            self.name = name
            self.version = version
            authors = strings("authors")
            license = v["license"].str
            description = v["description"].str
            repository = v["repository"].string
            homepage = v["homepage"].string
            keywords = strings("keywords")
            categories = strings("categories")
            disciplines = strings("disciplines")
            compiler = v["compiler"].string
            template = !v["template"].isNull
            updatedAt = v["updatedAt"].int ?? 0
        }

        public var spec: String { "@preview/\(name):\(version)" }
        public var thumbnail: String { "\(name)-\(version)-small.webp" }
    }

    /// A package and its releases, newest first.
    public final class Package {
        public let releases: [Release]
        init(releases: [Release]) { self.releases = releases }
        public var latest: Release { releases[0] }
        public var isTemplate: Bool { latest.template }
        public var firstReleased: Int { releases.last?.updatedAt ?? 0 }
    }

    /// Group the index's releases by package (newest first), packages by name.
    /// Entries this version can't read are skipped.
    public static func parseIndex(_ data: Data) throws -> [Package] {
        guard let json = JSON.parse(data: data), let values = json.array else {
            throw UniverseError(message: "Unreadable package index")
        }
        var byName: [String: [(Version, Release)]] = [:]
        for v in values {
            guard let r = Release(v), let version = Version(r.version) else { continue }
            byName[r.name, default: []].append((version, r))
        }
        return byName.keys.sorted().map { name in
            let rs = byName[name]!.sorted { $0.0 > $1.0 }
            return Package(releases: rs.map(\.1))
        }
    }

    public struct UniverseError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    /// A search: words that must each appear in a package, best in its name,
    /// and optionally `author:"Some One"` (or `author:someone`).
    public struct Query {
        public var words: [String]
        public var author: String?

        public init(_ text: String) {
            var t = text.lowercased()
            var author: String?
            if let at = t.range(of: "author:") {
                let rest = t[at.upperBound...]
                var who: Substring
                var end: String.Index
                if rest.first == "\"" {
                    let r = rest.dropFirst()
                    let close = r.firstIndex(of: "\"") ?? r.endIndex
                    who = r[..<close]
                    end = close < r.endIndex ? r.index(after: close) : r.endIndex
                } else {
                    let e = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
                    who = rest[..<e]
                    end = e
                }
                author = who.isEmpty ? nil : String(who)
                t.replaceSubrange(at.lowerBound..<end, with: " ")
            }
            words = t.split(whereSeparator: \.isWhitespace).map(String.init)
            self.author = author
        }

        /// How well `r` matches, or nil if it doesn't.
        public func score(_ r: Release) -> Int? {
            func has(_ list: [String], _ w: String) -> Bool { list.contains { $0.lowercased().contains(w) } }
            if let a = author, !has(r.authors, a) { return nil }
            let name = r.name.lowercased(), desc = r.description.lowercased()
            var score = 0
            for w in words {
                if name == w { score += 100 } else if name.hasPrefix(w) { score += 50 } else if name.contains(w) { score += 30 } else if has(r.keywords, w) { score += 20 } else if desc.contains(w) { score += 10 } else if has(r.authors, w) { score += 5 } else { return nil }
            }
            return score
        }
    }

    public enum Shelf: String, CaseIterable {
        case all = "All", packages = "Packages", templates = "Templates", bookmarks = "Bookmarks", local = "On This Computer"
    }

    public struct Filters: Equatable {
        public var sort = "best"
        public var categories: Set<String> = []
        public var disciplines: Set<String> = []
        public var recent = false
        public var repo = false
        public init() {}
        public var count: Int { categories.count + disciplines.count + (recent ? 1 : 0) + (repo ? 1 : 0) }
    }

    /// The packages a shelf shows for a search and filters, best first (or
    /// newest, by the sort).
    public static func filter(_ pkgs: [Package], query: Query, shelf: Shelf, filters f: Filters, bookmarks: Set<String>, now: Int) -> [Package] {
        var hits: [(Int, Int, Package)] = []
        for (i, p) in pkgs.enumerated() {
            let r = p.latest
            let onShelf: Bool
            switch shelf {
            case .packages: onShelf = !p.isTemplate
            case .templates: onShelf = p.isTemplate
            case .bookmarks: onShelf = bookmarks.contains(r.name)
            case .all, .local: onShelf = true
            }
            guard onShelf,
                  f.categories.isEmpty || r.categories.contains(where: f.categories.contains),
                  f.disciplines.isEmpty || r.disciplines.contains(where: f.disciplines.contains),
                  !f.recent || now - r.updatedAt < year,
                  !f.repo || r.repository != nil,
                  let s = query.score(r) else { continue }
            hits.append((s, i, p))
        }
        switch f.sort {
        case "updated": hits.sort { ($0.2.latest.updatedAt, -$0.1) > ($1.2.latest.updatedAt, -$1.1) }
        case "new": hits.sort { ($0.2.firstReleased, -$0.1) > ($1.2.firstReleased, -$1.1) }
        default: hits.sort { ($0.0, -$0.1) > ($1.0, -$1.1) } // ties stay by name
        }
        return hits.map(\.2)
    }

    /// "computer-science" → "Computer Science", "cv" → "CV".
    public static func label(_ slug: String) -> String {
        if slug == "cv" { return "CV" }
        return slug.split(separator: "-").map { w in w.prefix(1).uppercased() + w.dropFirst() }.joined(separator: " ")
    }

    /// "Name <https://…>" → ("Name", url).
    public static func author(_ s: String) -> (String, String?) {
        guard let r = s.range(of: " <") else { return (s.trimmingCharacters(in: .whitespaces), nil) }
        let name = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
        var rest = s[r.upperBound...]
        guard rest.hasSuffix(">") else { return (name, nil) }
        rest = rest.dropLast()
        return (name, rest.hasPrefix("http") ? String(rest) : nil)
    }

    public static func date(_ ts: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMMM yyyy"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    // MARK: on this computer

    /// A package version on disk.
    public struct Installed: Equatable {
        public var namespace: String
        public var name: String
        public var version: String
        public var dir: String
        public var description: String
        public var template: Bool
        public var spec: String { "@\(namespace)/\(name):\(version)" }
    }

    /// The packages under a Typst package directory (`namespace/name/version`).
    public static func installed(_ root: String) -> [Installed] {
        func dirs(_ p: String) -> [(String, String)] {
            ((try? FileManager.default.contentsOfDirectory(atPath: p)) ?? [])
                .filter { !$0.hasPrefix(".") } // unfinished downloads
                .map { ($0, Paths.join(p, $0)) }
                .filter { Paths.isDirectory($0.1) }
                .sorted { $0.0 < $1.0 }
        }
        var out: [Installed] = []
        for (ns, nsDir) in dirs(root) {
            for (name, nameDir) in dirs(nsDir) {
                let versions = dirs(nameDir).sorted { (Version($0.0) ?? Version("0.0.0")!) > (Version($1.0) ?? Version("0.0.0")!) }
                for (version, dir) in versions {
                    let manifest = Files.readUTF8(Paths.join(dir, "typst.toml")).map(TOML.parse) ?? [:]
                    let template = manifest.keys.contains { $0.hasPrefix("template.") }
                    out.append(Installed(namespace: ns, name: name, version: version, dir: dir,
                                         description: manifest["package.description"]?.string ?? "", template: template))
                }
            }
        }
        return out
    }

    /// Start a new package (optionally a template) in `dir`.
    public static func scaffold(dir: String, name: String, version: String, template: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: Paths.parent(dir), withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: false) // fails rather than touch an existing package
        var manifest = "[package]\nname = \"\(name)\"\nversion = \"\(version)\"\nentrypoint = \"lib.typ\"\nauthors = []\ndescription = \"\"\n"
        try "// Everything defined here can be imported by documents.\n\n#let template(doc) = {\n  set text(size: 11pt)\n  doc\n}\n"
            .write(toFile: Paths.join(dir, "lib.typ"), atomically: true, encoding: .utf8)
        if template {
            manifest += "\n[template]\npath = \"template\"\nentrypoint = \"main.typ\"\n"
            try fm.createDirectory(atPath: Paths.join(dir, "template"), withIntermediateDirectories: false)
            try "#import \"@local/\(name):\(version)\": template\n#show: template\n\n= Title\n"
                .write(toFile: Paths.join(dir, "template/main.typ"), atomically: true, encoding: .utf8)
        }
        try manifest.write(toFile: Paths.join(dir, "typst.toml"), atomically: true, encoding: .utf8)
    }
}
