import XCTest
@testable import PlarsKit

final class GitTests: XCTestCase {
    func testFileDiffMarksNewAndBinaryFiles() {
        let f = Git.fileDiff(path: "a.typ", old: "", new: "hello\nworld\n", state: "?")
        XCTAssertEqual(f.status, "A")
        XCTAssertEqual(f.added, 2)
        XCTAssertEqual(f.removed, 0)
        let changed = Git.fileDiff(path: "a.typ", old: "one\ntwo\n", new: "one\nthree\n", state: "M")
        XCTAssertEqual(changed.added, 1)
        XCTAssertEqual(changed.removed, 1)
        XCTAssertTrue(changed.lines.contains { $0.kind == .hunk })
        let bin = Git.fileDiff(path: "x.png", old: "\0PNG", new: "\0PNG2", state: "M")
        XCTAssertEqual(bin.lines.map(\.kind), [.note])
        let same = Git.fileDiff(path: "a.typ", old: "x\n", new: "x\n", state: "M")
        XCTAssertEqual(same.lines.first?.text, "No changes in the text")
    }

    func testParseStatusReadsBranchAndChanges() {
        let out = "# branch.oid 1234\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0"
            + "1 .M N... 100644 100644 100644 aaa bbb src/a file.typ\0"
            + "2 R. N... 100644 100644 100644 aaa bbb R100 new.typ\0old.typ\0"
            + "? notes.txt\0"
        let s = Git.parseStatus(out)
        XCTAssertEqual(Git.parseStatus("u AA N... 100644 100644 100644 100644 a b c both.typ\0").changes,
                       [Git.Change(path: "both.typ", index: "U", worktree: "U")])
        XCTAssertEqual(s.branch, "main")
        XCTAssertEqual(s.upstream, "origin/main")
        XCTAssertEqual(s.ahead, 2)
        XCTAssertEqual(s.behind, 1)
        XCTAssertFalse(s.unborn)
        XCTAssertEqual(s.changes, [
            Git.Change(path: "src/a file.typ", index: ".", worktree: "M"),
            Git.Change(path: "new.typ", index: "R", worktree: "."),
            Git.Change(path: "notes.txt", index: "?", worktree: "?"),
        ])
        XCTAssertTrue(Git.parseStatus("# branch.oid (initial)\0# branch.head main\0").unborn)
        XCTAssertEqual(s.oid, "1234")
        XCTAssertEqual(s.summary, "main ↑2 ↓1")
    }

    func c(_ h: String, _ p: [String]) -> Git.Commit { Git.Commit(hash: h, parents: p) }

    func testLayoutDrawsBranchesAndMerges() {
        // m merges b into a; both come from r
        let rows = Git.layout([c("m", ["a", "b"]), c("a", ["r"]), c("b", ["r"]), c("r", [])])
        typealias P = Git.Pair
        XCTAssertEqual(rows, [
            Git.Row(lane: 0, top: [], bottom: [P(0, 0), P(0, 1)], width: 2),
            Git.Row(lane: 0, top: [P(0, 0), P(1, 1)], bottom: [P(1, 1), P(0, 0)], width: 2),
            Git.Row(lane: 1, top: [P(0, 0), P(1, 1)], bottom: [P(0, 0), P(1, 1)], width: 2),
            Git.Row(lane: 0, top: [P(0, 0), P(1, 0)], bottom: [], width: 2),
        ])
    }

    func testLineChangesMarksAddedChangedAndDeletedLines() {
        // b changed, d added; then a line deleted between a and c
        XCTAssertEqual(Git.lineChanges("a\nb\nc\n", "a\nB\nc\nd\n"), [0, Git.modified, 0, Git.added, 0])
        XCTAssertEqual(Git.lineChanges("a\nb\nc\n", "a\nc\n"), [0, Git.deleted, 0])
        // the last lines deleted: the notch sits on the last line
        XCTAssertEqual(Git.lineChanges("a\nb\n", "a\n"), [0, Git.deleted])
        XCTAssertEqual(Git.lineChanges("", ""), [0])
    }

    func testTreeClassesColourFilesAndTheirFolders() {
        let ch = { (p: String, i: Character, w: Character) in Git.Change(path: p, index: i, worktree: w) }
        let m = Git.treeClasses([ch("doc/a.typ", ".", "M"), ch("doc/new.typ", "?", "?"), ch("doc/fig/x.png", "U", "U"),
                                 ch("old.typ", "D", "."), ch("gone/b.typ", ".", "D"), ch("other/c.typ", ".", "M")], prefix: "")
        XCTAssertEqual(m["doc/a.typ"], .warning)
        XCTAssertEqual(m["doc/new.typ"], .success)
        XCTAssertEqual(m["old.typ"], .error)
        // a folder takes its most serious change; a deleted file only marks its folder changed
        XCTAssertEqual(m["doc"], .error)
        XCTAssertEqual(m["doc/fig"], .error)
        XCTAssertEqual(m["gone"], .warning)
        // relative to a project in a subfolder of the repository
        let sub = Git.treeClasses([ch("doc/a.typ", ".", "M"), ch("other/c.typ", ".", "M")], prefix: "doc")
        XCTAssertEqual(sub, ["a.typ": .warning])
    }

    func testParseBranchesListsLocalThenUntrackedRemote() {
        let out = "refs/heads/main\nrefs/heads/feature/x\nrefs/remotes/origin/HEAD\nrefs/remotes/origin/main\n"
            + "refs/remotes/origin/feature/x\nrefs/remotes/origin/fix\n"
        XCTAssertEqual(Git.parseBranches(out), ["refs/heads/main", "refs/heads/feature/x", "refs/remotes/origin/fix"])
    }

    func testParseDiffReadsFilesHunksAndLines() {
        let out = "diff --git a/doc/a file.typ b/doc/a file.typ\nindex 1..2 100644\n--- a/doc/a file.typ\n+++ b/doc/a file.typ\n"
            + "@@ -1,3 +1,2 @@ = Title\n keep\n--- a rule\n-Hello world.\n+Hello there.\n\\ No newline at end of file\n"
            + "diff --git a/new.typ b/new.typ\nnew file mode 100644\n--- /dev/null\n+++ b/new.typ\n@@ -0,0 +1 @@\n+x\n"
            + "diff --git a/old.typ b/moved.typ\nsimilarity index 100%\nrename from old.typ\nrename to moved.typ\n"
            + "diff --git a/fig.png b/fig.png\nBinary files a/fig.png and b/fig.png differ\n"
            + "diff --git a/doc.pdf b/doc.pdf\n--- a/doc.pdf\n+++ b/doc.pdf\n@@ -1 +1 @@\n-%PDF\n+%PDF\0\u{01}\n"
        let files = Git.parseDiff(out)
        let summary = files.map { "\($0.path) \($0.status) \($0.added) \($0.removed) \($0.lines.count)" }
        XCTAssertEqual(summary, ["doc/a file.typ M 1 2 5", "new.typ A 1 0 2", "moved.typ R 0 0 1", "fig.png M 0 0 1", "doc.pdf M 0 0 1"])
        let a = files[0].lines
        XCTAssertEqual(a[0].kind, .hunk)
        XCTAssertEqual(a[0].text, "@@ -1,3 +1,2 @@ = Title")
        // a removed line that starts with "--" is a line, not a file header
        XCTAssertEqual(a[2].kind, .removed)
        XCTAssertEqual(a[2].text, "-- a rule")
        XCTAssertEqual(a[2].old, 2)
        XCTAssertNil(a[2].new)
        XCTAssertEqual(a[4].kind, .added)
        XCTAssertNil(a[4].old)
        XCTAssertEqual(a[4].new, 2)
        func words(_ l: Git.DiffLine) -> [String] { l.words.map { (l.text as NSString).substring(with: $0) } }
        XCTAssertEqual(words(a[3]), ["world."])
        XCTAssertEqual(words(a[4]), ["there."])
        XCTAssertEqual(files[2].from, "old.typ")
        XCTAssertEqual(files[4].lines[0].kind, .note)
        XCTAssertEqual(files[4].lines[0].text, "Binary file: not shown")
        // what Diff.unified writes, without `diff --git`
        let own = Git.parseDiff(Diff.unified("a\nb\n", "a\nc\n", name: "x.typ"))
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(own[0].path, "x.typ")
        XCTAssertEqual(own[0].added, 1)
        XCTAssertEqual(own[0].removed, 1)
    }

    func testUnifiedDiffHunks() {
        let old = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        var newLines = (1...30).map { "line \($0)" }
        newLines[2] = "changed 3"
        newLines.insert("added", at: 25)
        let u = Diff.unified(old, newLines.joined(separator: "\n") + "\n", name: "f")
        let hunks = u.components(separatedBy: "\n").filter { $0.hasPrefix("@@") }
        XCTAssertEqual(hunks, ["@@ -1,6 +1,6 @@", "@@ -23,6 +23,7 @@"])
        XCTAssertEqual(Diff.unified("same\n", "same\n", name: "f"), "")
    }

    func testParseLogReadsRecords() {
        let out = "abc\u{1f}def 123\u{1f}Ada\u{1f}ada@x\u{1f}1700000000\u{1f}HEAD -> main, tag: v1\u{1f}Fix it\u{1e}\n"
            + "def\u{1f}\u{1f}Ada\u{1f}ada@x\u{1f}1690000000\u{1f}\u{1f}Start\u{1e}\n"
        let log = Git.parseLog(out)
        XCTAssertEqual(log.count, 2)
        XCTAssertEqual(log[0].parents.count, 2)
        XCTAssertEqual(log[0].refs, ["HEAD -> main", "tag: v1"])
        XCTAssertEqual(log[0].subject, "Fix it")
        XCTAssertTrue(log[1].parents.isEmpty && log[1].refs.isEmpty)
    }

    func testRunsGitInARepository() throws {
        guard Git.executable != nil else { throw XCTSkip("no git") }
        let dir = NSTemporaryDirectory() + "plars-git-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        _ = Git.run(dir, ["init", "-q"])
        try "x".write(toFile: dir + "/a b.typ", atomically: true, encoding: .utf8)
        guard case let .success(out) = Git.run(dir, ["status", "--porcelain=v2", "--branch", "-z"]) else { return XCTFail() }
        let s = Git.parseStatus(out)
        XCTAssertTrue(s.unborn)
        XCTAssertEqual(s.changes, [Git.Change(path: "a b.typ", index: "?", worktree: "?")])
        guard case .failure = Git.run(dir, ["no-such-command"]) else { return XCTFail() }
    }
}

final class UniverseTests: XCTestCase {
    func testIndexGroupsReleasesNewestFirst() throws {
        let data = Data(#"""
        [
            {"name": "b", "version": "0.9.0", "updatedAt": 1, "template": {"path": "t"}},
            {"name": "a", "version": "0.1.0", "updatedAt": 5},
            {"name": "b", "version": "0.10.0", "updatedAt": 2, "categories": ["cv"]},
            {"name": "c", "version": "not-a-version"}
        ]
        """#.utf8)
        let pkgs = try Universe.parseIndex(data)
        XCTAssertEqual(pkgs.map(\.latest.name), ["a", "b"])
        XCTAssertEqual(pkgs[1].latest.version, "0.10.0")
        XCTAssertEqual(pkgs[1].firstReleased, 1)
        XCTAssertFalse(pkgs[1].isTemplate || pkgs[0].isTemplate)
        XCTAssertTrue(pkgs[1].releases[1].template)
    }

    func testQueryScoresNamesFirstAndFiltersAuthors() throws {
        let data = Data(#"""
        [
            {"name": "cetz", "version": "0.1.0", "description": "Drawing", "authors": ["Johannes Wolf <https://x>"]},
            {"name": "fletcher", "version": "0.1.0", "description": "Diagrams with cetz", "authors": ["Joseph"]}
        ]
        """#.utf8)
        let pkgs = try Universe.parseIndex(data)
        func score(_ q: String, _ i: Int) -> Int? { Universe.Query(q).score(pkgs[i].latest) }
        XCTAssertEqual(score("cetz", 0), 100)
        XCTAssertEqual(score("cetz", 1), 10)
        XCTAssertNil(score("cetz nope", 0))
        XCTAssertEqual(score("author:\"johannes wolf\" draw", 0), 10)
        XCTAssertNil(score("author:joseph", 0))
        XCTAssertEqual(score("", 1), 0)
        XCTAssertEqual(Universe.author("Johannes Wolf <https://x>").0, "Johannes Wolf")
        XCTAssertEqual(Universe.author("Johannes Wolf <https://x>").1, "https://x")
        XCTAssertEqual(Universe.label("computer-science"), "Computer Science")
        let hits = Universe.filter(pkgs, query: Universe.Query("cetz"), shelf: .all, filters: Universe.Filters(), bookmarks: [], now: 0)
        XCTAssertEqual(hits.map(\.latest.name), ["cetz", "fletcher"])
        let none = Universe.filter(pkgs, query: Universe.Query(""), shelf: .templates, filters: Universe.Filters(), bookmarks: [], now: 0)
        XCTAssertTrue(none.isEmpty)
    }

    func testScaffoldAndInstalled() throws {
        let root = NSTemporaryDirectory() + "plars-pkgs-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Universe.scaffold(dir: root + "/local/thing/0.1.0", name: "thing", version: "0.1.0", template: true)
        try Universe.scaffold(dir: root + "/local/thing/0.2.0", name: "thing", version: "0.2.0", template: false)
        XCTAssertThrowsError(try Universe.scaffold(dir: root + "/local/thing/0.2.0", name: "thing", version: "0.2.0", template: false))
        let inst = Universe.installed(root)
        XCTAssertEqual(inst.map(\.spec), ["@local/thing:0.2.0", "@local/thing:0.1.0"])
        XCTAssertEqual(inst.map(\.template), [false, true])
    }
}

final class DocIndexTests: XCTestCase {
    func testParseNavReadsTheDocsContents() {
        // shaped like typst.app/docs: a header nav first, upper-case tags
        let html = #"""
        <nav><ul><li><a href="/">Home</a></li></ul></nav>
            <NAV class="folding"><DIV class="search"><INPUT/></DIV><UL id="search-results"></UL>
            <UL><LI aria-expanded="false"><A href="/docs/" aria-current="page">Overview</A></LI>
            <LI><A href="/docs/reference/">Reference</A><BUTTON><IMG alt="Expand"/></BUTTON>
              <UL><LI class="category">Library</LI>
                <LI><A href="/docs/reference/model/">Model</A>
                  <UL><LI><A href="/docs/reference/model/cite/">Cite &amp; Quote</A></LI></UL></LI>
              </UL></LI></UL></NAV><footer><a href="/x">X</a></footer>
        """#
        func leaf(_ t: String, _ u: String, _ c: [DocNode] = []) -> DocNode { DocNode(title: t, url: "https://typst.app\(u)", children: c) }
        let nodes = DocIndex.parseNav(html)
        XCTAssertEqual(nodes, [
            leaf("Overview", "/docs/"),
            leaf("Reference", "/docs/reference/", [
                DocNode(title: "Library", url: nil),
                leaf("Model", "/docs/reference/model/", [leaf("Cite & Quote", "/docs/reference/model/cite/")]),
            ]),
        ])
        let found = DocIndex.matches(nodes, query: "cite")
        XCTAssertEqual(found.map { "\($0.0.title)|\($0.1)" }, ["Cite & Quote|Reference › Model"])
    }
}

final class KeymapTests: XCTestCase {
    func testLookupSequencesAndPrefixes() {
        let vscode = Keymaps.get("vscode")
        #if os(macOS)
        let p: KeyMods = .command
        #else
        let p: KeyMods = .control
        #endif
        XCTAssertEqual(vscode.lookup([Chord("d", p)]), .command("cursor.add-next-match"))
        XCTAssertEqual(vscode.lookup([Chord("k", p)]), .prefix)
        XCTAssertEqual(vscode.lookup([Chord("k", p), Chord("d", p)]), .command("cursor.skip-match"))
        XCTAssertEqual(vscode.lookup([Chord("q", [.shift])]), .none)
        XCTAssertEqual(Keymaps.get("nope").id, "default")
        // Emacs keeps Control
        XCTAssertEqual(Keymaps.get("emacs").lookup([Chord("x", .control), Chord("s", .control)]), .command("win.save"))
    }

    func testAccelsDropKeysTheKeymapUses() {
        let emacs = Keymaps.get("emacs")
        #if os(macOS)
        // Command shortcuts stay for Emacs on macOS
        XCTAssertEqual(emacs.accel(for: "win.save"), [Chord("s", .command)])
        #endif
        let jb = Keymaps.get("jetbrains")
        // JetBrains uses <Ctrl>d for duplicate, <Ctrl>b for goto definition
        let p = KeyMods.primary
        XCTAssertFalse(jb.accel(for: "win.toggle-sidebar").contains(Chord("b", p)))
        XCTAssertTrue(jb.accel(for: "win.goto-definition").contains(Chord("b", p)))
        XCTAssertEqual(jb.action(forAccel: Chord("f12")), "win.goto-definition")
        XCTAssertEqual(Keymaps.get("default").accel(for: "win.zoom-in"), [Chord("plus", p), Chord("equal", p)])
    }

    func testEventChordsAndLabels() {
        let chords = Keymaps.eventChords(typed: "question", base: "slash", mods: [.command, .shift])
        XCTAssertEqual(chords, [Chord("question", [.command, .shift]), Chord("slash", [.command, .shift]), Chord("question", .command)])
        XCTAssertEqual(Keymaps.eventChords(typed: "l", base: "l", mods: [.command, .shift]), [Chord("l", [.command, .shift])])
        XCTAssertEqual(Chord("k", [.command, .shift]).label, "⇧⌘K")
        XCTAssertEqual(Chord("up", .option).label, "⌥↑")
        XCTAssertEqual(Chord.parse("<Ctrl><Shift>slash", ctrlIsCommand: true), Chord("slash", [.command, .shift]))
        XCTAssertFalse(Keymaps.describe("line.duplicate").isEmpty)
        for km in Keymaps.all {
            for (_, cmd) in km.bindings {
                XCTAssertFalse(Keymaps.describe(cmd).isEmpty, "\(km.id): \(cmd) has no description")
            }
        }
    }
}
