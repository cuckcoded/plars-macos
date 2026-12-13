import XCTest
@testable import PlarsKit

final class JSONTests: XCTestCase {
    func testRoundTrip() {
        let text = #"{"a":1,"b":[true,false,null],"c":"x\"y\né😀","d":-1.5,"e":{}}"#
        let v = JSON.parse(text)!
        XCTAssertEqual(v["a"].int, 1)
        XCTAssertEqual(v["b"][0].bool, true)
        XCTAssertTrue(v["b"][2].isNull)
        XCTAssertEqual(v["c"].string, "x\"y\né😀")
        XCTAssertEqual(v["d"].double, -1.5)
        XCTAssertEqual(JSON.parse(v.serialized()), v)
        XCTAssertNil(JSON.parse("{bad}"))
        XCTAssertEqual(JSON(42).serialized(), "42")
    }

    func testSubscriptSet() {
        var v: JSON = ["jsonrpc": "2.0"]
        v["params"] = ["x": 1]
        XCTAssertEqual(v["params"]["x"].int, 1)
        v["params"] = .null
        XCTAssertTrue(v["params"].isNull)
    }
}

final class RPCTests: XCTestCase {
    /// An unknown header, a lowercase length, a body that isn't JSON, a frame without a length.
    func testReadFrameSkipsWhatItCannotRead() {
        let input = "Content-Length: 7\r\n\r\n{\"a\":1}Content-Type: application/json\r\ncontent-length: 3\r\n\r\nbad\r\nContent-Length: 2\r\n\r\n[]"
        var r = FrameReader()
        // fed in pieces, as pipes deliver it
        var out: [JSON] = []
        for chunk in Array(input.utf8).chunked(5) { out += r.feed(chunk) }
        XCTAssertEqual(out, [["a": 1], []])
    }

    func testEncode() {
        let d = FrameReader.encode(["a": "é"])
        XCTAssertEqual(String(decoding: d, as: UTF8.self), "Content-Length: 10\r\n\r\n{\"a\":\"é\"}")
    }

    /// A negative length used to build a reversed range and trap.
    func testNegativeLengthIsSkipped() {
        var r = FrameReader()
        let out = r.feed(Array("Content-Length: -5\r\n\r\nContent-Length: 2\r\n\r\n{}".utf8))
        XCTAssertEqual(out, [[:]])
    }

    func testManyFramesInOneFeed() {
        var data = Data()
        for i in 0..<5000 { data.append(FrameReader.encode(["i": JSON(i)])) }
        var r = FrameReader()
        let out = r.feed([UInt8](data))
        XCTAssertEqual(out.count, 5000)
        XCTAssertEqual(out.last?["i"].int, 4999)
        // and a frame split across feeds still comes out whole
        let one = [UInt8](FrameReader.encode(["x": "y"]))
        XCTAssertEqual(r.feed(Array(one[..<10])), [])
        XCTAssertEqual(r.feed(Array(one[10...])), [["x": "y"]])
    }

    /// Writing to a child that has exited raised SIGPIPE and killed the app.
    func testSendAfterChildExitDoesNotKillUs() throws {
        let t = try Transport(argv: ["/bin/sh", "-c", "exit 0"], cwd: "/")
        let deadline = Date().addingTimeInterval(10)
        while t.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertFalse(t.isRunning)
        for i in 0..<3 { t.send(["jsonrpc": "2.0", "method": JSON("m\(i)")]) }
        t.waitForWrites()
        t.kill()
        t.waitForWrites()
    }

    /// At quit: a child that exits when its input closes is left to do so...
    func testFinishLetsTheChildExit() throws {
        let t = try Transport(argv: ["/bin/sh", "-c", "cat >/dev/null"], cwd: "/")
        let start = Date()
        t.finish(within: 5)
        XCTAssertFalse(t.isRunning)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    }

    /// ...and one that doesn't is terminated once the time is up.
    func testFinishTerminatesAStuckChild() throws {
        let t = try Transport(argv: ["/bin/sh", "-c", "exec sleep 30"], cwd: "/")
        let start = Date()
        t.finish(within: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let deadline = Date().addingTimeInterval(5)
        while t.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertFalse(t.isRunning)
    }
}

extension Array {
    func chunked(_ n: Int) -> [[Element]] {
        stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) }
    }
}

final class FilesTests: XCTestCase {
    var tmp: String!

    override func setUp() {
        tmp = NSTemporaryDirectory() + "plars-test-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
    }

    func testCopyAllCopiesFoldersNextToAFreeName() throws {
        let src = tmp + "/a.d"
        try FileManager.default.createDirectory(atPath: src + "/sub", withIntermediateDirectories: true)
        try "hi".write(toFile: src + "/sub/x.typ", atomically: true, encoding: .utf8)
        let to = Files.freeName(src)
        XCTAssertEqual(to, tmp + "/a 2.d")
        try Files.copyAll(src, to)
        XCTAssertEqual(Files.readUTF8(to + "/sub/x.typ"), "hi")
        XCTAssertEqual(Files.freeName(src), tmp + "/a 3.d")
        // never overwrites
        XCTAssertThrowsError(try Files.copyAll(src, to))
    }

    func testWriteAtomicKeepsPermissionsAndSymlinks() throws {
        let script = tmp + "/build.sh"
        try "old".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let link = tmp + "/link.sh"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: script)

        try Files.writeAtomic(link, "new")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link)[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(Files.readUTF8(script), "new")
        let perms = try FileManager.default.attributesOfItem(atPath: script)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue ?? 0 & 0o777, 0o755)
        // a new file in a new folder, and no temporary file left behind
        try Files.writeAtomic(tmp + "/sub/new.typ", "x")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp).count, 3)
    }

    func testNamesAndRenames() throws {
        XCTAssertTrue(Files.isValidName("notes.typ"))
        for bad in ["", ".", "..", "a/b", "x\0y"] { XCTAssertFalse(Files.isValidName(bad), bad) }
        XCTAssertTrue(Files.isValidRelativePath("sub/new.typ"))
        for bad in ["../x.typ", "sub//x", "/abs", "a/./b", ""] { XCTAssertFalse(Files.isValidRelativePath(bad), bad) }

        let a = tmp + "/main.typ"
        try "x".write(toFile: a, atomically: true, encoding: .utf8)
        try "y".write(toFile: tmp + "/other.typ", atomically: true, encoding: .utf8)
        // never onto another file
        XCTAssertThrowsError(try Files.renameEntry(a, to: "other.typ"))
        XCTAssertEqual(Files.readUTF8(tmp + "/other.typ"), "y")
        XCTAssertThrowsError(try Files.renameEntry(a, to: "../escape.typ"))
        // a change of case only (on a case-insensitive disk the new name "exists")
        let up = try Files.renameEntry(a, to: "Main.typ")
        XCTAssertEqual(up, tmp + "/Main.typ")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tmp).contains("Main.typ"))
        XCTAssertEqual(Files.readUTF8(up), "x")
        XCTAssertTrue(Files.sameFile(up, up))
        XCTAssertFalse(Files.sameFile(up, tmp + "/other.typ"))
    }

    func testThumbnailNamesStayInTheCache() {
        XCTAssertNil(Net.thumbnail("../../evil"))
        XCTAssertNil(Net.thumbnail(".hidden.png"))
        XCTAssertNil(Net.thumbnail("a/b.png"))
    }

    /// Replacing the file used to leave its other hard links on the old text.
    func testWriteAtomicKeepsHardLinks() throws {
        let a = tmp + "/a.typ", b = tmp + "/b.typ"
        try "old".write(toFile: a, atomically: true, encoding: .utf8)
        XCTAssertEqual(link(a, b), 0)
        try Files.writeAtomic(a, "new")
        XCTAssertEqual(Files.readUTF8(b), "new")
        var st = stat()
        XCTAssertEqual(stat(a, &st), 0)
        XCTAssertEqual(st.st_nlink, 2)
    }

    /// A new file gets the usual permissions (not the temporary file's 0600);
    /// an existing one keeps its own.
    func testWriteAtomicPermissions() throws {
        func mode(_ p: String) -> mode_t {
            var st = stat()
            XCTAssertEqual(stat(p, &st), 0)
            return st.st_mode & 0o7777
        }
        let plain = tmp + "/plain.typ"
        let fd = open(plain, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        XCTAssertGreaterThanOrEqual(fd, 0)
        close(fd)

        let fresh = tmp + "/fresh.typ"
        try Files.writeAtomic(fresh, "new")
        XCTAssertEqual(mode(fresh), mode(plain))

        let script = tmp + "/run.sh"
        try Files.writeAtomic(script, "echo old")
        XCTAssertEqual(chmod(script, 0o750), 0)
        try Files.writeAtomic(script, "echo new")
        XCTAssertEqual(mode(script), 0o750)
        XCTAssertEqual(Files.readUTF8(script), "echo new")
    }

    #if canImport(Darwin)
    /// Finder tags and other extended attributes survive a save.
    func testWriteAtomicKeepsExtendedAttributes() throws {
        let f = tmp + "/tagged.typ"
        try "old".write(toFile: f, atomically: true, encoding: .utf8)
        let value = Array("plars".utf8)
        XCTAssertEqual(setxattr(f, "org.plars.test", value, value.count, 0, 0), 0)
        try Files.writeAtomic(f, "new")
        var buf = [UInt8](repeating: 0, count: 16)
        let n = getxattr(f, "org.plars.test", &buf, buf.count, 0, 0)
        XCTAssertEqual(n, value.count)
        XCTAssertEqual(Array(buf.prefix(max(0, n))), value)
    }
    #endif

    func testGuessMain() throws {
        try "".write(toFile: tmp + "/b.typ", atomically: true, encoding: .utf8)
        try "".write(toFile: tmp + "/a.typ", atomically: true, encoding: .utf8)
        XCTAssertEqual(Project.guessMain(tmp), tmp + "/a.typ")
        try "".write(toFile: tmp + "/report.typ", atomically: true, encoding: .utf8)
        XCTAssertEqual(Project.guessMain(tmp), tmp + "/report.typ")
        try FileManager.default.createDirectory(atPath: tmp + "/template", withIntermediateDirectories: true)
        try "".write(toFile: tmp + "/template/thesis.typ", atomically: true, encoding: .utf8)
        try "[package]\nname = \"x\" # a comment\n\n[template]\npath = \"template\"\nentrypoint = \"thesis.typ\"\n"
            .write(toFile: tmp + "/typst.toml", atomically: true, encoding: .utf8)
        XCTAssertEqual(Project.guessMain(tmp), tmp + "/template/thesis.typ")
    }

    func testSettingsDefaultsMigrationAndBadFiles() throws {
        let path = tmp + "/settings.json"
        try #"{"vim_mode": true, "font_size": 15, "unknown": 1}"#.write(toFile: path, atomically: true, encoding: .utf8)
        let s = Settings.load(path: path)
        XCTAssertEqual(s.data.keymap, "vim")
        XCTAssertEqual(s.data.fontSize, 15)
        XCTAssertEqual(s.data.tabWidth, 2)
        var heard: [String] = []
        s.connect { heard.append($0) }
        for i in 0..<12 { s.addRecent("/p\(i)") }
        s.addRecent("/p3")
        XCTAssertEqual(s.data.recentProjects.count, 10)
        XCTAssertEqual(s.data.recentProjects.first, "/p3")
        XCTAssertEqual(heard.last, "recent_projects")
        XCTAssertEqual(Settings.load(path: path).data.recentProjects.first, "/p3")

        try "{not json".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(Settings.load(path: path).data, SettingsData())
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".bad"))
    }

    func testFindOutputAndTOML() {
        XCTAssertEqual(Project.findOutput(["result": [["path": "/x/a.pdf"]]]), "/x/a.pdf")
        XCTAssertEqual(Project.findOutput("/y.png"), "/y.png")
        XCTAssertNil(Project.findOutput(["n": 1]))
        let t = TOML.parse("[package]\nname = \"cetz\"\nkeywords = [\n  \"a\", # x\n  \"b\"\n]\nversion = '1.0.0'\n")
        XCTAssertEqual(t["package.name"]?.string, "cetz")
        XCTAssertEqual(t["package.keywords"]?.strings, ["a", "b"])
        XCTAssertEqual(t["package.version"]?.string, "1.0.0")
    }

    func testLineIndexAndTextEdits() {
        let text = "a😀b\nsecond\n"
        let idx = LineIndex(text)
        XCTAssertEqual(idx.lineCount, 3)
        XCTAssertEqual(idx.offset(line: 0, character: 3), 3) // after the surrogate pair
        XCTAssertEqual(idx.offset(line: 0, character: 99), 4)
        XCTAssertEqual(idx.offset(line: 9, character: 0), (text as NSString).length)
        XCTAssertEqual(idx.position(6).line, 1)
        let edits: [JSON] = [
            ["range": ["start": ["line": 1, "character": 0], "end": ["line": 1, "character": 6]], "newText": "2nd"],
            ["range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 1]], "newText": "A"],
        ]
        XCTAssertEqual(TextEdits.apply(edits, to: text), "A😀b\n2nd\n")
    }
}

final class MarkdownTests: XCTestCase {
    func testDocBlocksFromATinymistHover() {
        // shortened from tinymist's hover on `lorem`
        let md = "```typc\nlet lorem(\n  words: int,\n) = str;\n```\n\n---\n\nCreates blind text.\n\n"
            + "This yields a _Lorem Ipsum_ text of `words` words.\n\n## Example\n\n"
            + "```typ\n>>> #set page(width: 5cm)\n= Blind Text\n#lorem(30)\n```\n\n"
            + "# Positional Parameters\n\n- one\n- two & <more>\n\n---\n\n"
            + "[Open docs](https://typst.app/docs/reference/text/lorem/?a=1&b=2)"
        let blocks = Markdown.docBlocks(md)
        func text(_ b: Markdown.DocBlock) -> String? { if case let .text(s) = b { return Markdown.markup(s) }; return nil }
        XCTAssertEqual(blocks.count, 7)
        XCTAssertEqual(blocks[0], .code("let lorem(\n  words: int,\n) = str;"))
        XCTAssertEqual(blocks[1], .rule)
        XCTAssertEqual(text(blocks[2]), "Creates blind text.\n\nThis yields a <i>Lorem Ipsum</i> text of <tt>words</tt> words.\n\n<b>Example</b>")
        XCTAssertEqual(blocks[3], .code("= Blind Text\n#lorem(30)"))
        XCTAssertEqual(text(blocks[4]), "<span size='large' weight='bold'>Positional Parameters</span>\n\n• one\n• two &amp; &lt;more&gt;")
        XCTAssertEqual(blocks[5], .rule)
        XCTAssertEqual(text(blocks[6]), "<a href=\"https://typst.app/docs/reference/text/lorem/?a=1&amp;b=2\">Open docs</a>")
        XCTAssertEqual(Markdown.markup(Markdown.docSpans("Hi `x`\n\n```\na<b\n```")), "Hi <tt>x</tt>\n\n<tt>a&lt;b</tt>")
    }

    func testHTML() {
        let html = Markdown.html("# Title\n\nSome **bold** and *it* `code` ~~gone~~ [link](https://x.y \"t\")\n\n![img](a.png)\n\n1. one\n2. two\n\n- [x] done\n- [ ] todo\n\n| a | b |\n|:--|--:|\n| 1 | 2 |\n\n> quote\n\n<div align=\"center\">raw</div>\n\n    indented")
        XCTAssertTrue(html.contains("<h1 id=\"title\">Title</h1>"), html)
        XCTAssertTrue(html.contains("<strong>bold</strong>"))
        XCTAssertTrue(html.contains("<em>it</em>"))
        XCTAssertTrue(html.contains("<code>code</code>"))
        XCTAssertTrue(html.contains("<del>gone</del>"))
        XCTAssertTrue(html.contains("<a href=\"https://x.y\" title=\"t\">link</a>"))
        XCTAssertTrue(html.contains("<img src=\"a.png\" alt=\"img\" />"))
        XCTAssertTrue(html.contains("<ol>\n<li>one\n</li>"))
        XCTAssertTrue(html.contains("checked"))
        XCTAssertTrue(html.contains("<th style=\"text-align: left\">a</th>"))
        XCTAssertTrue(html.contains("<blockquote>"))
        XCTAssertTrue(html.contains("<div align=\"center\">raw</div>"))
        XCTAssertTrue(html.contains("<pre><code>indented"))
        XCTAssertEqual(Markdown.html("snake_case_name and __strong__"), "<p>snake_case_name and <strong>strong</strong></p>\n")
    }
}

final class MarkdownLimitsTests: XCTestCase {
    /// Crafted nesting used to take seconds (quadratic) or more.
    func testPathologicalInputIsFast() {
        let inputs = [
            String(repeating: ">", count: 20_000) + " x",
            String(repeating: "*a ", count: 20_000) + String(repeating: "_b ", count: 20_000),
            String(repeating: "[a", count: 50_000),
            String(repeating: "[", count: 5_000) + "x" + String(repeating: "](u)", count: 5_000),
            (0..<200).map { String(repeating: "  ", count: $0) + "- x" }.joined(separator: "\n"),
        ]
        for md in inputs {
            let t = Date()
            _ = Markdown.parse(md)
            _ = Markdown.docBlocks(md)
            XCTAssertLessThan(Date().timeIntervalSince(t), 3, String(md.prefix(20)))
        }
    }

    func testDeepNestingStillParses() {
        guard case let .quote(inner)? = Markdown.parse(">>> deep").first else { return XCTFail() }
        guard case .quote? = inner.first else { return XCTFail() }
        // past the limit the rest is text, not lost
        let deep = Markdown.plain(Markdown.inlines(String(repeating: "*", count: 1) + String(repeating: "[", count: 40) + "x" + String(repeating: "](u)", count: 40) + "*"))
        XCTAssertTrue(deep.contains("x"), deep)
    }
}

final class LSPTests: XCTestCase {
    func testTinymistConfig() {
        let c = LSPClient.tinymistConfig()
        XCTAssertEqual(c["exportPdf"].string, "never")
        XCTAssertEqual(c["preview"]["background"]["enabled"].bool, false)
    }

    /// A client whose server died used to queue every request and every
    /// full-text change forever.
    func testDeadServerFailsRequestsAndQueuesNothing() throws {
        let exited = expectation(description: "exit event")
        // `sh lsp` fails at once: no such script
        let client = try LSPClient(tinymist: "/bin/sh", root: NSTemporaryDirectory()) { ev in
            if case .exit = ev { exited.fulfill() }
        }
        wait(for: [exited], timeout: 10)
        XCTAssertTrue(client.finished)
        XCTAssertEqual(client.waitingCount, 0)
        for i in 0..<100 { client.didChange(path: "/tmp/x.typ", text: String(repeating: "x", count: 1000), version: i) }
        let failed = expectation(description: "request fails")
        client.request("textDocument/hover", [:]) { res in
            if case .failure = res { failed.fulfill() }
        }
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(client.waitingCount, 0)
    }

    /// Requests made before the server is ready fail when it is stopped,
    /// and a stopped client's exit doesn't reach the handler.
    func testStopFailsQueuedRequests() throws {
        var events: [String] = []
        let client = try LSPClient(tinymist: "/bin/sh", root: NSTemporaryDirectory()) { ev in
            if case .exit = ev { events.append("exit") }
        }
        let failed = expectation(description: "queued request fails")
        client.request("textDocument/hover", [:]) { res in
            if case .failure = res { failed.fulfill() }
        }
        client.stop()
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(client.waitingCount, 0)
        // give the child time to exit and its event time to arrive
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(events, [])
    }
}

final class LinksTests: XCTestCase {
    private func action(_ s: String) -> LinkAction { LinkAction.of(URL(string: s)!) }

    func testContentLinksNeverLaunchAnything() {
        XCTAssertEqual(action("https://typst.app/universe"), .open)
        XCTAssertEqual(action("http://example.com"), .open)
        XCTAssertEqual(action("mailto:someone@example.com"), .open)
        // a file is shown in Finder, never opened: an .app or .command would run
        XCTAssertEqual(action("file:///Applications/Calculator.app"), .reveal)
        XCTAssertEqual(action("file:///tmp/x.command"), .reveal)
        // another app's scheme asks first
        XCTAssertEqual(action("x-apple.systempreferences:com.apple.preference.security"), .ask)
        XCTAssertEqual(action("vscode://file/etc/passwd"), .ask)
        XCTAssertEqual(action("javascript:alert(1)"), .refuse)
        XCTAssertEqual(action("data:text/html,hi"), .refuse)
        XCTAssertEqual(action("http:///nohost"), .refuse)
        XCTAssertEqual(action("JavaScript:alert(1)"), .refuse)
    }

    func testOriginIsExact() {
        let ok = URL(string: "http://127.0.0.1:1234/page")!
        XCTAssertTrue(Links.isOrigin(ok, scheme: "http", host: "127.0.0.1", port: 1234))
        for bad in ["http://127.0.0.1:12345/", "http://127.0.0.1.evil.example:1234/", "https://127.0.0.1:1234/", "http://127.0.0.1/", "file:///127.0.0.1:1234"] {
            XCTAssertFalse(Links.isOrigin(URL(string: bad)!, scheme: "http", host: "127.0.0.1", port: 1234), bad)
        }
    }

    func testDomain() {
        XCTAssertTrue(Links.isOnDomain(URL(string: "https://typst.app/docs")!, "typst.app"))
        XCTAssertTrue(Links.isOnDomain(URL(string: "https://www.typst.app/docs")!, "typst.app"))
        XCTAssertFalse(Links.isOnDomain(URL(string: "https://eviltypst.app/docs")!, "typst.app"))
        XCTAssertFalse(Links.isOnDomain(URL(string: "http://typst.app/docs")!, "typst.app"))
        XCTAssertFalse(Links.isOnDomain(URL(string: "https://typst.app.evil.example/")!, "typst.app"))
        XCTAssertEqual(Links.withoutFragment(URL(string: "https://a.b/c/#top")!), "https://a.b/c/")
    }
}

final class BreakpointTests: XCTestCase {
    func testBreakpointsFollowTheirLines() {
        // Return at the start of line 3: its text, and its breakpoint, move to line 4
        XCTAssertEqual(Breakpoints.shift([1, 3, 5], editLine: 3, atLineStart: true, delta: 1), [1, 4, 6])
        // Return in the middle of line 3: the breakpoint stays with the line's start
        XCTAssertEqual(Breakpoints.shift([1, 3, 5], editLine: 3, atLineStart: false, delta: 1), [1, 3, 6])
        // lines 4 and 5 deleted (joined into 3): theirs land on 3, later ones move up
        XCTAssertEqual(Breakpoints.shift([3, 4, 5, 9], editLine: 3, atLineStart: false, delta: -2), [3, 7])
        XCTAssertEqual(Breakpoints.shift([2, 8], editLine: 4, atLineStart: true, delta: 0), [2, 8])
    }
}
