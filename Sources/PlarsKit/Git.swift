import Foundation

/// Git: running the `git` command (so remotes use the user's SSH agent,
/// credential helpers and config) and reading what it prints.
public enum Git {
    // MARK: running

    public static var executable: String? { Env.which("git") }

    /// Run `git args` in `dir`: its output, or its error message.
    public static func run(_ dir: String, _ args: [String], input: String? = nil) -> Result<String, GitError> {
        guard let git = executable else { return .failure(GitError(message: "Couldn’t run git: git is not installed")) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        // a repository's config may name a program for status to run: opening a folder mustn't run it.
        // File names as they are, not quoted with octal escapes (perché.typ)
        p.arguments = ["-c", "core.fsmonitor=", "-c", "core.quotePath=false"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        p.environment = Env.childEnvironment([
            // fail rather than wait for a password on a terminal nobody sees
            "GIT_TERMINAL_PROMPT": "0",
            // nor for an editor nobody sees (a merge message, an interactive rebase)
            "GIT_EDITOR": "true",
            // status runs in the background: its optional index lock would make the user's own git commands fail
            "GIT_OPTIONAL_LOCKS": "0",
        ])
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        do { try p.run() } catch { return .failure(GitError(message: "Couldn’t run git: \(error.localizedDescription)")) }
        if let input { inp.fileHandleForWriting.write(Data(input.utf8)) }
        try? inp.fileHandleForWriting.close()
        // read both pipes concurrently so neither fills up
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        let o = String(decoding: outData, as: UTF8.self), e = String(decoding: errData, as: UTF8.self)
        if p.terminationStatus == 0 { return .success(o) }
        let msg = (e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? o : e).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(GitError(message: msg))
    }

    public struct GitError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
        public init(message: String) { self.message = message }
    }

    /// The repository's top folder, if `dir` is in one.
    public static func toplevel(_ dir: String) -> String? {
        if case let .success(s) = run(dir, ["rev-parse", "--show-toplevel"]) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return nil
    }

    public static let logFormat = "--format=%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s%x1e"
    /// only the newest commits are shown
    public static let logLimit = "1000"

    // MARK: status

    public struct Status: Equatable {
        /// `(detached)` without a branch
        public var branch = ""
        public var upstream: String?
        public var ahead = 0
        public var behind = 0
        /// HEAD's commit, `(initial)` before the first
        public var oid = ""
        /// no commits yet
        public var unborn = false
        public var changes: [Change] = []
        public init() {}

        /// "main ↑2 ↓1"
        public var summary: String {
            var s = branch
            if ahead > 0 { s += " ↑\(ahead)" }
            if behind > 0 { s += " ↓\(behind)" }
            return s
        }
    }

    /// A changed path, relative to the repository, with its state in the index
    /// and in the working tree (`.` unchanged, `M`, `A`, `D`, `R`, `?` untracked…).
    public struct Change: Equatable, Hashable {
        public var path: String
        public var index: Character
        public var worktree: Character
        public init(path: String, index: Character, worktree: Character) {
            self.path = path
            self.index = index
            self.worktree = worktree
        }

        public var staged: Bool { index != "." && index != "?" }

        /// What it shows: the working tree's state, else the index's.
        public var state: Character { worktree != "." ? worktree : index }
    }

    public enum Severity: Int, Comparable {
        case success = 0, warning = 1, error = 2
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    /// Green new, red deleted or in conflict, yellow otherwise.
    public static func severity(_ state: Character) -> Severity {
        switch state {
        case "?", "A": return .success
        case "D", "U": return .error
        default: return .warning
        }
    }

    /// The output of `git status --porcelain=v2 --branch -z`.
    public static func parseStatus(_ out: String) -> Status {
        var s = Status()
        var fields = out.components(separatedBy: "\0")[...]
        while let f = fields.popFirst() {
            if f.hasPrefix("# ") {
                let header = f.dropFirst(2)
                guard let sp = header.firstIndex(of: " ") else { continue }
                let key = header[..<sp], value = String(header[header.index(after: sp)...])
                switch key {
                case "branch.oid":
                    s.unborn = value == "(initial)"
                    s.oid = value
                case "branch.head": s.branch = value
                case "branch.upstream": s.upstream = value
                case "branch.ab":
                    for n in value.split(separator: " ") {
                        if n.hasPrefix("+") { s.ahead = Int(n.dropFirst()) ?? 0 } else if n.hasPrefix("-") { s.behind = Int(n.dropFirst()) ?? 0 }
                    }
                default: break
                }
                continue
            }
            // fields before the path, which may hold spaces
            let n: Int
            switch f.first {
            case "1": n = 9
            case "2": n = 10
            case "u": n = 11
            case "?": n = 2
            default: continue
            }
            let parts = f.split(separator: " ", maxSplits: n - 1, omittingEmptySubsequences: false)
            if parts.count == n {
                // unmerged entries say how each side changed (UU, AA, DU…): all conflicts here
                let xy = n == 2 ? "??" : n == 11 ? "UU" : String(parts[1])
                let chars = Array(xy)
                s.changes.append(Change(path: String(parts[n - 1]), index: chars.first ?? ".", worktree: chars.count > 1 ? chars[1] : "."))
            }
            if f.hasPrefix("2") { _ = fields.popFirst() } // the path it was renamed or copied from
        }
        return s
    }

    /// Severities for the sidebar, by path relative to the project folder
    /// (`prefix` in the repository): each changed file, and each folder above
    /// one in the colour of its most serious change.
    public static func treeClasses(_ changes: [Change], prefix: String) -> [String: Severity] {
        var m: [String: Severity] = [:]
        let pre = prefix.isEmpty ? "" : (prefix.hasSuffix("/") ? prefix : prefix + "/")
        for c in changes {
            guard pre.isEmpty || c.path.hasPrefix(pre) else { continue }
            let rel = String(c.path.dropFirst(pre.count))
            if rel.isEmpty { continue }
            let state = c.state
            m[rel] = severity(state)
            // a deleted file isn't in the tree: its folders just show a change
            let up: Severity = state == "D" ? .warning : severity(state)
            var parts = rel.split(separator: "/").map(String.init)
            parts.removeLast()
            while !parts.isEmpty {
                let dir = parts.joined(separator: "/")
                if let e = m[dir] { if up > e { m[dir] = up } } else { m[dir] = up }
                parts.removeLast()
            }
        }
        return m
    }

    // MARK: change bars

    public static let added: UInt8 = 1
    public static let modified: UInt8 = 2
    /// lines were deleted above this one
    public static let deleted: UInt8 = 3

    /// For each line of `new`, how it differs from `old`.
    public static func lineChanges(_ old: String, _ new: String) -> [UInt8] {
        let a = Diff.lines(old).map(String.init), b = Diff.lines(new).map(String.init)
        var marks = [UInt8](repeating: 0, count: new.components(separatedBy: "\n").count)
        let last = marks.count - 1
        for op in Diff.ops(a, b) {
            switch op {
            case let .insert(_, n, len): for k in n..<min(n + len, marks.count) { marks[k] = added }
            case let .replace(_, _, n, len): for k in n..<min(n + len, marks.count) { marks[k] = modified }
            case let .delete(_, _, n):
                let k = min(n, last)
                if marks[k] == 0 { marks[k] = deleted }
            case .equal: break
            }
        }
        return marks
    }

    // MARK: branches and log

    /// The branches to switch to, from `git for-each-ref --format=%(refname)`:
    /// the local ones, then remote ones without a local branch of their name.
    public static func parseBranches(_ out: String) -> [String] {
        let lines = out.split(separator: "\n").map(String.init)
        let local = lines.compactMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : nil }
        var v = local.map { "refs/heads/\($0)" }
        for r in lines where r.hasPrefix("refs/remotes/") {
            let rb = r.dropFirst("refs/remotes/".count)
            if rb.hasSuffix("/HEAD") { continue }
            if let slash = rb.firstIndex(of: "/"), local.contains(String(rb[rb.index(after: slash)...])) { continue }
            v.append(r)
        }
        return v
    }

    public struct Commit: Equatable {
        public var hash: String
        public var parents: [String]
        public var author: String
        public var email: String
        public var time: Int
        /// `HEAD -> main`, `origin/main`, `tag: v1.0`
        public var refs: [String]
        public var subject: String
        public init(hash: String, parents: [String], author: String = "", email: String = "", time: Int = 0, refs: [String] = [], subject: String = "") {
            self.hash = hash
            self.parents = parents
            self.author = author
            self.email = email
            self.time = time
            self.refs = refs
            self.subject = subject
        }
    }

    /// The output of `git log` with `logFormat`.
    public static func parseLog(_ out: String) -> [Commit] {
        out.components(separatedBy: "\u{1e}").compactMap { rec in
            var r = Substring(rec)
            while r.first == "\n" { r = r.dropFirst() }
            let f = r.components(separatedBy: "\u{1f}")
            guard f.count == 7 else { return nil }
            return Commit(
                hash: f[0],
                parents: f[1].split(whereSeparator: \.isWhitespace).map(String.init),
                author: f[2], email: f[3], time: Int(f[4]) ?? 0,
                refs: f[5].components(separatedBy: ", ").filter { !$0.isEmpty },
                subject: f[6])
        }
    }

    /// Where a commit's row draws: its lane, and the lines in its upper and
    /// lower half as (from lane, to lane).
    public struct Row: Equatable {
        public var lane: Int
        public var top: [Pair]
        public var bottom: [Pair]
        public var width: Int
        public init(lane: Int, top: [Pair], bottom: [Pair], width: Int) {
            self.lane = lane
            self.top = top
            self.bottom = bottom
            self.width = width
        }
    }

    public struct Pair: Equatable {
        public var from: Int
        public var to: Int
        public init(_ from: Int, _ to: Int) { self.from = from; self.to = to }
    }

    /// The graph for commits in topological order, children first. Each lane
    /// holds the commit it waits for; a commit takes the leftmost lane waiting
    /// for it, hands it to its first parent and opens lanes for the others.
    public static func layout(_ commits: [Commit]) -> [Row] {
        var lanes: [String?] = []
        func freeLane() -> Int {
            if let i = lanes.firstIndex(where: { $0 == nil }) { return i }
            lanes.append(nil)
            return lanes.count - 1
        }
        return commits.map { c in
            let me = c.hash
            let lane = lanes.firstIndex(where: { $0 == me }) ?? freeLane()
            // every open lane comes down; those waiting for this commit bend into it
            let top: [Pair] = lanes.enumerated().compactMap { i, l in l.map { Pair(i, $0 == me ? lane : i) } }
            for i in lanes.indices where lanes[i] == me { lanes[i] = nil }
            var bottom: [Pair] = lanes.enumerated().compactMap { i, l in l == nil ? nil : Pair(i, i) }
            for (k, p) in c.parents.enumerated() {
                // the first parent goes on in this lane, even if another waits for it too:
                // they meet at the parent, in the leftmost of them, so a branch stays straight
                let to: Int
                if k > 0, let j = lanes.firstIndex(where: { $0 == p }) {
                    to = j
                } else {
                    let j = k == 0 ? lane : freeLane()
                    if j >= lanes.count { lanes.append(nil) }
                    lanes[j] = p
                    to = j
                }
                bottom.append(Pair(lane, to))
            }
            while let last = lanes.last, last == nil { lanes.removeLast() }
            let width = (top + bottom).flatMap { [$0.from, $0.to] }.reduce(lane, max) + 1
            return Row(lane: lane, top: top, bottom: bottom, width: width)
        }
    }

    // MARK: diffs

    public enum LineKind: Equatable {
        case context, added, removed
        /// `@@ -8,4 +8,5 @@`
        case hunk
        /// says why there are no lines (a binary file, no text changes)
        case note
    }

    public struct DiffLine: Equatable {
        public var kind: LineKind
        public var old: Int?
        public var new: Int?
        public var text: String
        /// the words that changed against the paired line, as UTF-16 ranges
        public var words: [NSRange] = []
    }

    public struct FileDiff: Equatable {
        public var path: String
        /// where a renamed file came from
        public var from: String?
        /// `A` added, `D` deleted, `R` renamed, `M` modified
        public var status: Character = "M"
        public var added = 0
        public var removed = 0
        public var lines: [DiffLine] = []

        init(path: String) { self.path = path }

        mutating func note(_ text: String) {
            added = 0
            removed = 0
            lines = [DiffLine(kind: .note, text: text)]
        }

        /// A NUL byte means a binary file git took for text (a PDF): nobody reads it.
        mutating func finish() {
            if lines.contains(where: { $0.text.contains("\0") }) {
                note("Binary file: not shown")
            } else if lines.isEmpty {
                note("No changes in the text")
            } else {
                Git.markWords(&lines)
            }
        }
    }

    /// The path in `diff --git a/P b/P`; a rename names two, and `rename to` corrects it.
    static func headerPath(_ rest: String) -> String {
        let r = Array(rest)
        let n = max(0, r.count - 5) / 2
        if rest.hasPrefix("a/"), 2 + n <= r.count, n + 5 <= r.count {
            let a = String(r[2..<2 + n]), b = String(r[(n + 5)...])
            if a == b { return a }
        }
        if let range = rest.range(of: " b/") {
            var a = String(rest[..<range.lowerBound])
            if a.hasPrefix("a/") { a.removeFirst(2) }
            return a
        }
        return rest
    }

    /// The files, hunks and lines of a unified diff, as `git show` or `Diff.unified` writes it.
    public static func parseDiff(_ text: String) -> [FileDiff] {
        var files: [FileDiff] = []
        var oldLeft = 0, newLeft = 0, old = 0, new = 0
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        func path(_ p: String, _ side: String) -> String {
            var p = p
            while p.hasSuffix("\t") { p.removeLast() }
            return p.hasPrefix(side) ? String(p.dropFirst(side.count)) : p
        }
        for var line in lines {
            if line.hasSuffix("\r") { line.removeLast() }
            let first = line.first
            // a hunk line starts with ' ', '+', '-' or '\'; anything else ends it, whatever its counts said
            let inHunk = (oldLeft > 0 || newLeft > 0) && (first == nil || first == " " || first == "+" || first == "-" || first == "\\")
            if inHunk, !files.isEmpty {
                let kind: LineKind
                switch first {
                case "+": kind = .added
                case "-": kind = .removed
                case "\\": continue // "\ No newline at end of file"
                default: kind = .context
                }
                let o: Int? = kind == .added ? nil : old
                let n: Int? = kind == .removed ? nil : new
                if o != nil { old += 1; oldLeft = max(0, oldLeft - 1) }
                if n != nil { new += 1; newLeft = max(0, newLeft - 1) }
                if kind == .added { files[files.count - 1].added += 1 }
                if kind == .removed { files[files.count - 1].removed += 1 }
                files[files.count - 1].lines.append(DiffLine(kind: kind, old: o, new: n, text: String(line.dropFirst())))
                continue
            }
            if line.hasPrefix("diff --git ") {
                files.append(FileDiff(path: headerPath(String(line.dropFirst("diff --git ".count)))))
            } else if line.hasPrefix("@@ ") {
                let h = line.dropFirst(3)
                let ranges: Substring, context: Substring
                if let r = h.range(of: " @@") { ranges = h[..<r.lowerBound]; context = h[r.upperBound...] } else { ranges = h; context = "" }
                func range(_ r: Substring?, _ sign: Character) -> (Int, Int) {
                    var r = r ?? "0"
                    if r.first == sign { r = r.dropFirst() } else { r = "0" }
                    let parts = r.split(separator: ",", maxSplits: 1)
                    return (Int(parts.first ?? "0") ?? 0, parts.count > 1 ? Int(parts[1]) ?? 1 : 1)
                }
                let it = ranges.split(separator: " ")
                (old, oldLeft) = range(it.count > 0 ? it[0] : nil, "-")
                (new, newLeft) = range(it.count > 1 ? it[1] : nil, "+")
                if !files.isEmpty {
                    files[files.count - 1].lines.append(DiffLine(kind: .hunk, text: "@@ \(ranges) @@\(context)"))
                }
            } else if line.hasPrefix("--- ") {
                let p = String(line.dropFirst(4))
                // `Diff.unified` writes no `diff --git` line: its file starts here
                if files.last.map({ !$0.lines.isEmpty }) ?? true {
                    files.append(FileDiff(path: path(p, "a/")))
                }
                if p == "/dev/null" { files[files.count - 1].status = "A" }
            } else if line.hasPrefix("+++ "), !files.isEmpty {
                let p = String(line.dropFirst(4))
                if p == "/dev/null" { files[files.count - 1].status = "D" } else { files[files.count - 1].path = path(p, "b/") }
            } else if !files.isEmpty {
                let i = files.count - 1
                if line.hasPrefix("new file mode") {
                    files[i].status = "A"
                } else if line.hasPrefix("deleted file mode") {
                    files[i].status = "D"
                } else if line.hasPrefix("rename from ") {
                    files[i].from = String(line.dropFirst("rename from ".count))
                    files[i].status = "R"
                } else if line.hasPrefix("rename to ") {
                    files[i].path = String(line.dropFirst("rename to ".count))
                } else if line.hasPrefix("Binary files ") {
                    files[i].lines.append(DiffLine(kind: .note, text: "Binary file: not shown"))
                }
            }
        }
        for i in files.indices { files[i].finish() }
        return files
    }

    /// Pair each run of removed lines with the added lines after it, and mark the words that changed.
    static func markWords(_ lines: inout [DiffLine]) {
        var i = 0
        while i < lines.count {
            var dels = 0
            while i + dels < lines.count, lines[i + dels].kind == .removed { dels += 1 }
            var adds = 0
            while i + dels + adds < lines.count, lines[i + dels + adds].kind == .added { adds += 1 }
            // each added line with the next removed one alike enough, in order; a few ahead at most
            var from = 0
            for t in 0..<adds {
                var d = from
                while d < min(dels, from + 8) {
                    if let (o, n) = wordSpans(lines[i + d].text, lines[i + dels + t].text) {
                        lines[i + d].words = o
                        lines[i + dels + t].words = n
                        from = d + 1
                        break
                    }
                    d += 1
                }
            }
            i += max(dels + adds, 1)
        }
    }

    /// UTF-16 ranges of the words that differ between two versions of a line,
    /// when the lines are alike enough for that to help.
    public static func wordSpans(_ old: String, _ new: String) -> ([NSRange], [NSRange])? {
        let a = Diff.words(old), b = Diff.words(new)
        let script = Diff.ops(a.map(String.init), b.map(String.init))
        if Diff.ratio(script, oldCount: a.count, newCount: b.count) < 0.5 { return nil }
        let la = a.map { $0.utf16.count }, lb = b.map { $0.utf16.count }
        func offset(_ lens: [Int], _ i: Int) -> Int { lens[0..<i].reduce(0, +) }
        var os: [NSRange] = [], ns: [NSRange] = []
        for op in script {
            switch op {
            case .equal: break
            case let .delete(o, len, _):
                os.append(NSRange(location: offset(la, o), length: la[o..<o + len].reduce(0, +)))
            case let .insert(_, n, len):
                ns.append(NSRange(location: offset(lb, n), length: lb[n..<n + len].reduce(0, +)))
            case let .replace(o, ol, n, nl):
                os.append(NSRange(location: offset(la, o), length: la[o..<o + ol].reduce(0, +)))
                ns.append(NSRange(location: offset(lb, n), length: lb[n..<n + nl].reduce(0, +)))
            }
        }
        return (os, ns)
    }

    /// The diff of a file's text at HEAD (`old`, empty when it's new) against
    /// the file on disk (`new`, empty when deleted); `state` as `Change.state`.
    public static func fileDiff(path: String, old: String, new: String, state: Character) -> FileDiff {
        var f: FileDiff
        if old.contains("\0") || new.contains("\0") {
            f = FileDiff(path: path)
            f.note("Binary file: not shown")
        } else if let d = parseDiff(Diff.unified(old, new, name: path)).last {
            f = d
        } else {
            f = FileDiff(path: path)
            f.finish()
        }
        f.status = state == "?" ? "A" : state
        return f
    }

    /// "a minute ago"-style relative dates are left to the UI; this is the plain date.
    public static func date(_ ts: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMMM yyyy, HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }
}
