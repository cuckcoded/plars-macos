import Foundation

public enum Plars {
    public static let version = "0.4.0"
    /// How Plars introduces itself when downloading packages and the package index.
    public static let userAgent = "plars-macos/\(version)"
    public static let docsURL = "https://typst.app/docs/"
    public static let website = "https://github.com/cuckcoded/plars"
}

// MARK: - paths

public enum Paths {
    public static func uri(_ path: String) -> String {
        URL(fileURLWithPath: path).absoluteString
    }

    public static func path(fromURI uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return url.path
    }

    public static func isTypst(_ path: String) -> Bool {
        (path as NSString).pathExtension == "typ"
    }

    public static func basename(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    public static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    public static func join(_ a: String, _ b: String) -> String {
        (a as NSString).appendingPathComponent(b)
    }

    /// `path` relative to `root` when inside it.
    public static func relative(_ path: String, to root: String?) -> String {
        guard let root, !root.isEmpty else { return path }
        let r = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(r) ? String(path.dropFirst(r.count)) : path
    }

    public static func isInside(_ path: String, _ dir: String) -> Bool {
        path == dir || path.hasPrefix(dir.hasSuffix("/") ? dir : dir + "/")
    }

    /// The canonical path (symlinks resolved, like realpath), or `path` itself
    /// if it doesn't exist.
    public static func canonical(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(r) }
        return String(cString: r)
    }

    public static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    public static func isDirectory(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }

    public static func isFile(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && !d.boolValue
    }

    public static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    public static var home: String { NSHomeDirectory() }

    /// `~/…` for paths in the home folder.
    public static func tilde(_ path: String) -> String {
        let h = home
        if path == h { return "~" }
        return path.hasPrefix(h + "/") ? "~" + path.dropFirst(h.count) : path
    }

    /// Where Plars keeps its settings.
    public static var configDir: String {
        if let x = ProcessInfo.processInfo.environment["PLARS_CONFIG_DIR"], !x.isEmpty { return x }
        #if os(macOS)
        return join(join(home, "Library/Application Support"), "Plars")
        #else
        let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? join(home, ".config")
        return join(base, "plars")
        #endif
    }

    /// Where Plars keeps downloaded indexes and thumbnails.
    public static var cacheDir: String {
        if let x = ProcessInfo.processInfo.environment["PLARS_CACHE_DIR"], !x.isEmpty { return x }
        #if os(macOS)
        return join(join(home, "Library/Caches"), "Plars")
        #else
        let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? join(home, ".cache")
        return join(base, "plars")
        #endif
    }
}

// MARK: - files

public enum Files {
    /// `path`, or if that's taken the first free `stem 2.ext`, `stem 3.ext`, …
    public static func freeName(_ path: String) -> String {
        if !Paths.exists(path) { return path }
        let dir = Paths.parent(path)
        let name = Paths.basename(path)
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var i = 2
        while true {
            let cand = Paths.join(dir, ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)")
            if !Paths.exists(cand) { return cand }
            i += 1
        }
    }

    /// Write `data` to `path` through a temporary file, so an interrupted write
    /// never leaves half a file. Keeps the file's permissions (a script stays
    /// executable) and writes through a symlink rather than replacing it.
    public static func writeAtomic(_ path: String, _ data: Data) throws {
        let target = Paths.exists(path) ? Paths.canonical(path) : path
        let dir = Paths.parent(target)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // hidden, so the file tree never shows it
        let tmp = Paths.join(dir, ".\(Paths.basename(target)).plars-tmp")
        guard FileManager.default.createFile(atPath: tmp, contents: data) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp])
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target), let perms = attrs[.posixPermissions] {
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp)
        }
        if rename(tmp, target) != 0 {
            let err = errno
            unlink(tmp)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    public static func writeAtomic(_ path: String, _ text: String) throws {
        try writeAtomic(path, Data(text.utf8))
    }

    /// Copy a file or a whole folder; symlinks are copied as links, never
    /// followed, and nothing is ever overwritten.
    public static func copyAll(_ from: String, _ to: String) throws {
        let fm = FileManager.default
        if Paths.exists(to) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: to])
        }
        let attrs = try fm.attributesOfItem(atPath: from)
        let type = attrs[.type] as? FileAttributeType
        if type == .typeSymbolicLink {
            try fm.createSymbolicLink(atPath: to, withDestinationPath: try fm.destinationOfSymbolicLink(atPath: from))
        } else if type == .typeDirectory {
            try fm.createDirectory(atPath: to, withIntermediateDirectories: false)
            for name in try fm.contentsOfDirectory(atPath: from) {
                try copyAll(Paths.join(from, name), Paths.join(to, name))
            }
        } else {
            try fm.copyItem(atPath: from, toPath: to)
        }
    }

    /// Reads a file as strict UTF-8 (nil for binary or other encodings).
    public static func readUTF8(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Size of a file or a folder's contents in bytes.
    public static func size(_ path: String) -> Int64 {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return 0 }
        if (attrs[.type] as? FileAttributeType) == .typeDirectory {
            var total: Int64 = 0
            for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
                total += size(Paths.join(path, name))
            }
            return total
        }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    public static func formatSize(_ bytes: Int64) -> String {
        let units = ["bytes", "kB", "MB", "GB"]
        var v = Double(bytes)
        var i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(bytes) bytes" : String(format: "%.1f %@", v, units[i])
    }
}

// MARK: - projects

public enum Project {
    /// The file a project's preview and debugger use unless told otherwise.
    public static func guessMain(_ root: String) -> String? {
        // a Typst Universe template package points at its entrypoint
        if let text = Files.readUTF8(Paths.join(root, "typst.toml")),
           let entry = TOML.parse(text)["template.entrypoint"]?.string {
            for base in [Paths.join(root, "template"), root] {
                let p = Paths.join(base, entry)
                if Paths.isFile(p) { return p }
            }
        }
        for name in ["main.typ", "index.typ", "document.typ", "report.typ", "paper.typ"] {
            let p = Paths.join(root, name)
            if Paths.isFile(p) { return p }
        }
        let typs = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
            .filter { Paths.isTypst($0) }
            .map { Paths.join(root, $0) }
            .filter { Paths.isFile($0) }
            .sorted()
        return typs.first
    }

    /// The output file named in tinymist's answer to an export command.
    public static func findOutput(_ v: JSON) -> String? {
        switch v {
        case let .string(s): return s
        case let .object(o):
            for k in ["path", "output", "file"] {
                if let s = v[k].string { return s }
            }
            for (_, val) in o.sorted(by: { $0.0 < $1.0 }) {
                if let s = findOutput(val) { return s }
            }
            return nil
        case let .array(a):
            for val in a { if let s = findOutput(val) { return s } }
            return nil
        default: return nil
        }
    }

    /// tinymist: the configured path, $PLARS_TINYMIST, the PATH and the
    /// usual install places.
    public static func findTinymist(configured: String) -> String? {
        let env = ProcessInfo.processInfo.environment["PLARS_TINYMIST"] ?? ""
        for cand in [configured, env] where !cand.isEmpty {
            let expanded = (cand as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: expanded), Paths.isFile(expanded) { return expanded }
        }
        if let p = Env.which("tinymist") { return p }
        // bundled next to the app's executable
        let bundled = Paths.join(Paths.parent(CommandLine.arguments.first ?? ""), "tinymist")
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return nil
    }
}

// MARK: - text positions

/// Line starts of a text in UTF-16 units (what NSString and LSP count).
public struct LineIndex {
    public let starts: [Int]
    public let length: Int

    public init(_ text: NSString) {
        var s = [0]
        let n = text.length
        var i = 0
        let buf = UnsafeMutablePointer<unichar>.allocate(capacity: max(n, 1))
        defer { buf.deallocate() }
        text.getCharacters(buf, range: NSRange(location: 0, length: n))
        while i < n {
            if buf[i] == 10 { s.append(i + 1) }
            i += 1
        }
        starts = s
        length = n
    }

    public init(_ text: String) { self.init(text as NSString) }

    public var lineCount: Int { starts.count }

    /// 0-based line of UTF-16 offset `offset`.
    public func line(of offset: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// End of line `line`, before its line break.
    public func lineEnd(_ line: Int) -> Int {
        guard line + 1 < starts.count else { return length }
        return starts[line + 1] - 1
    }

    public func lineStart(_ line: Int) -> Int {
        starts[max(0, min(line, starts.count - 1))]
    }

    /// The UTF-16 offset of an LSP position (clamped to the line).
    public func offset(line: Int, character: Int) -> Int {
        if line >= starts.count { return length }
        if line < 0 { return 0 }
        return min(starts[line] + max(0, character), lineEnd(line))
    }

    public func offset(_ pos: JSON) -> Int {
        offset(line: pos["line"].int ?? 0, character: pos["character"].int ?? 0)
    }

    public func position(_ offset: Int) -> (line: Int, character: Int) {
        let l = line(of: offset)
        return (l, offset - starts[l])
    }

    public func lspPosition(_ offset: Int) -> JSON {
        let p = position(offset)
        return ["line": JSON(p.line), "character": JSON(p.character)]
    }

    public func range(_ r: JSON) -> NSRange {
        let s = offset(r["start"]), e = offset(r["end"])
        return NSRange(location: min(s, e), length: abs(e - s))
    }
}

public enum TextEdits {
    /// LSP TextEdits as replacements, bottom-most first so earlier ranges stay valid.
    public static func replacements(_ edits: [JSON], in text: NSString) -> [(NSRange, String)] {
        let idx = LineIndex(text)
        let sorted = edits.sorted { a, b in
            let pa = (a["range"]["start"]["line"].int ?? 0, a["range"]["start"]["character"].int ?? 0)
            let pb = (b["range"]["start"]["line"].int ?? 0, b["range"]["start"]["character"].int ?? 0)
            return pa < pb
        }
        return sorted.reversed().map { (idx.range($0["range"]), $0["newText"].str) }
    }

    public static func apply(_ edits: [JSON], to text: String) -> String {
        let s = NSMutableString(string: text)
        for (r, t) in replacements(edits, in: s) { s.replaceCharacters(in: r, with: t) }
        return s as String
    }
}

// MARK: - scheduling

/// Runs the latest scheduled block after a quiet period, on the main queue.
public final class Debouncer {
    private var item: DispatchWorkItem?
    public let delay: TimeInterval

    public init(_ delay: TimeInterval) { self.delay = delay }

    public func schedule(_ block: @escaping () -> Void) {
        item?.cancel()
        let w = DispatchWorkItem(block: block)
        item = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    public func cancel() {
        item?.cancel()
        item = nil
    }

    public var isPending: Bool { item.map { !$0.isCancelled } ?? false }
}

/// Run `work` on a background queue, then `done` with its result on the main queue.
public func background<T>(_ work: @escaping () -> T, done: @escaping (T) -> Void) {
    let box = UnsafeTransfer((work, done))
    DispatchQueue.global(qos: .userInitiated).async {
        let r = box.value.0()
        let result = UnsafeTransfer(r)
        DispatchQueue.main.async { box.value.1(result.value) }
    }
}

/// Moves a value across queues where the code guarantees it's safe.
public struct UnsafeTransfer<T>: @unchecked Sendable {
    public let value: T
    public init(_ value: T) { self.value = value }
}

// MARK: - TOML

/// Just enough TOML for typst.toml: tables, strings, numbers, booleans and
/// arrays of those. Keys come out dotted: `package.name`, `template.path`.
public enum TOML {
    public enum Value: Equatable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case array([Value])

        public var string: String? { if case let .string(s) = self { return s }; return nil }
        public var strings: [String] {
            if case let .array(a) = self { return a.compactMap(\.string) }
            if case let .string(s) = self { return [s] }
            return []
        }
    }

    public static func parse(_ text: String) -> [String: Value] {
        var out: [String: Value] = [:]
        var table = ""
        var lines = text.components(separatedBy: "\n")[...]
        while let raw = lines.popFirst() {
            var line = stripComment(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                table = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t"))
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "")
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            // multi-line arrays
            if value.hasPrefix("[") {
                while !balanced(value), let next = lines.popFirst() {
                    value += " " + stripComment(next).trimmingCharacters(in: .whitespaces)
                }
            }
            line = value
            if let v = parseValue(Substring(line)) {
                out[table.isEmpty ? key : "\(table).\(key)"] = v
            }
        }
        return out
    }

    private static func balanced(_ s: String) -> Bool {
        var depth = 0
        var inStr = false
        var prev: Character = " "
        for c in s {
            if c == "\"" && prev != "\\" { inStr.toggle() }
            if !inStr {
                if c == "[" { depth += 1 }
                if c == "]" { depth -= 1 }
            }
            prev = c
        }
        return depth <= 0
    }

    private static func stripComment(_ s: String) -> String {
        var inStr = false
        var prev: Character = " "
        for (i, c) in zip(s.indices, s) {
            if c == "\"" && prev != "\\" { inStr.toggle() }
            if c == "#" && !inStr { return String(s[..<i]) }
            prev = c
        }
        return s
    }

    private static func parseValue(_ s: Substring) -> Value? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("\"\"\"") { return .string(String(t.dropFirst(3).dropLast(3))) }
        if t.hasPrefix("\"") || t.hasPrefix("'") {
            var out = ""
            var it = t.dropFirst().makeIterator()
            let quote = t.first!
            while let c = it.next() {
                if c == quote { break }
                if c == "\\" && quote == "\"", let n = it.next() {
                    switch n {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    default: out.append(n)
                    }
                } else {
                    out.append(c)
                }
            }
            return .string(out)
        }
        if t == "true" { return .bool(true) }
        if t == "false" { return .bool(false) }
        if t.hasPrefix("[") {
            var items: [Value] = []
            var inner = Substring(t.dropFirst())
            if inner.hasSuffix("]") { inner = inner.dropLast() }
            var current = ""
            var inStr = false
            var depth = 0
            for c in inner {
                if c == "\"" { inStr.toggle() }
                if !inStr && c == "[" { depth += 1 }
                if !inStr && c == "]" { depth -= 1 }
                if c == "," && !inStr && depth == 0 {
                    if let v = parseValue(Substring(current)) { items.append(v) }
                    current = ""
                } else {
                    current.append(c)
                }
            }
            if !current.trimmingCharacters(in: .whitespaces).isEmpty, let v = parseValue(Substring(current)) { items.append(v) }
            return .array(items)
        }
        if let d = Double(t.replacingOccurrences(of: "_", with: "")) { return .number(d) }
        return nil
    }
}
