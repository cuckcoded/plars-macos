import Foundation
import XCTest
@testable import PlarsKit

/// A text view stand-in: a string, a selection and an undo stack.
final class MemoryHost: TextHost {
    var buffer: NSMutableString
    var selection = (ins: 0, bound: 0)
    var clipboard: String?
    var messages: [String] = []
    var undoStack: [String] = []
    var redoStack: [String] = []
    var groupDepth = 0
    var tabWidth = 2
    var pageLines = 10
    var lineComment: String? = "//"
    var blockComment: (String, String)? = ("/*", "*/")
    weak var model: EditorModel?
    /// Called with the selection an undo leaves, as NSTextView selects the restored text.
    var undoSelects: ((Int, Int) -> Void)?

    init(_ s: String) { buffer = NSMutableString(string: s) }

    var text: NSString { buffer }
    var string: String { buffer as String }

    func replace(_ range: NSRange, with string: String) {
        if groupDepth == 0 { undoStack.append(self.string); redoStack = [] }
        buffer.replaceCharacters(in: range, with: string)
    }
    func beginEditGroup() {
        if groupDepth == 0 { undoStack.append(string); redoStack = [] }
        groupDepth += 1
    }
    func endEditGroup() { groupDepth -= 1 }
    func showPrimary(ins: Int, bound: Int) { selection = (ins, bound) }
    func caretsChanged() {}
    func scrollToCaret() {}
    func setClipboard(_ s: String) { clipboard = s }
    func clipboardText() -> String? { clipboard }
    func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(string)
        buffer.setString(s)
        model?.setPrimary(0, 0)
        if let f = undoSelects, buffer.length > 0 { model?.setPrimary(1, 0); f(1, 0) }
    }
    func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(string)
        buffer.setString(s)
    }
    func showMessage(_ s: String) { messages.append(s) }
    func centerOnCaret() {}
    func showGotoLine() {}
}

/// "|" marks the caret, "[" "]" a selection (bound … ins).
func setup(_ marked: String) -> (MemoryHost, EditorModel) {
    var s = marked
    var carets: [Caret] = []
    while let r = s.range(of: "|") ?? s.range(of: "[") {
        let off = s.utf16.distance(from: s.startIndex, to: r.lowerBound)
        if s[r] == "|" {
            s.removeSubrange(r)
            carets.append(Caret(at: off))
        } else {
            s.removeSubrange(r)
            let e = s.range(of: "]")!
            let end = s.utf16.distance(from: s.startIndex, to: e.lowerBound)
            s.removeSubrange(e)
            carets.append(Caret(end, off))
        }
    }
    let host = MemoryHost(s)
    let model = EditorModel()
    model.host = host
    host.model = model
    model.setCarets(carets.isEmpty ? [Caret(at: 0)] : carets)
    return (host, model)
}

func render(_ host: MemoryHost, _ model: EditorModel) -> String {
    let s = NSMutableString(string: host.string)
    let marks = model.carets.flatMap { c -> [(Int, String)] in
        c.isEmpty ? [(c.ins, "|")] : [(c.start, "["), (c.end, "]")]
    }.sorted { $0.0 > $1.0 }
    for (p, m) in marks { s.insert(m, at: p) }
    return s as String
}

final class EditorModelTests: XCTestCase {
    func run(_ start: String, _ cmds: String..., expect: String, file: StaticString = #filePath, line: UInt = #line) {
        let (host, model) = setup(start)
        for c in cmds { XCTAssertTrue(model.run(c), "unknown command \(c)", file: file, line: line) }
        XCTAssertEqual(render(host, model), expect, file: file, line: line)
    }

    func testLines() {
        run("a|b\ncd\n", "line.duplicate", expect: "ab\na|b\ncd\n")
        run("ab\nc|d\nef", "line.delete", expect: "ab\n|ef")
        run("ab\nc|d\nef", "line.move-up", expect: "c|d\nab\nef")
        run("ab\nc|d\nef", "line.move-down", expect: "ab\nef\nc|d")
        run("a|b\ncd", "line.join", expect: "a|b cd")
        run("ab\nc|d", "line.join-previous", expect: "ab| cd")
        run("  a|b\ncd", "line.insert-below", expect: "  ab\n  |\ncd")
        run("a|b\ncd", "line.copy-up", expect: "a|b\nab\ncd")
    }

    func testComments() {
        run("a|b\ncd", "comment.line", expect: "// a|b\ncd")
        run("// a|b\ncd", "comment.line", expect: "a|b\ncd")
        run("[ab\nc]d", "comment.line", expect: "// [ab\n// c]d")
        run("x [ab] y", "comment.block", expect: "x /* [ab */] y")
        run("x [/* ab */] y", "comment.block", expect: "x ab| y")
    }

    func testCarets() {
        let (host, model) = setup("ab|c\ndef\nghi")
        _ = model.run("cursor.add-below")
        _ = model.run("cursor.add-below")
        XCTAssertEqual(model.carets.count, 3)
        model.insertAtCarets(["X"])
        XCTAssertEqual(host.string, "abXc\ndeXf\nghXi")
        _ = model.run("cursor.add-above") // shrinks the column again
        XCTAssertEqual(model.carets.count, 2)
        model.deleteAtCarets(.charLeft)
        XCTAssertEqual(host.string, "abc\ndef\nghXi")
        model.clearCarets()
        XCTAssertEqual(model.carets.count, 1)
    }

    func testNextMatchAndMerge() {
        let (host, model) = setup("foo [foo] bar foo")
        _ = model.run("cursor.add-next-match")
        XCTAssertEqual(model.carets.count, 2)
        _ = model.run("cursor.select-all-matches")
        XCTAssertEqual(model.carets.count, 3)
        model.insertAtCarets(["x"])
        XCTAssertEqual(host.string, "x x bar x")
        // carets that end up together merge
        model.setCarets([Caret(at: 1), Caret(at: 1), Caret(at: 3)])
        XCTAssertEqual(model.carets.count, 2)
    }

    func testExtraCaretsFollowTyping() {
        let (_, model) = setup("|ab\ncd|")
        // typing at the primary caret (done by the view itself)
        model.textChanged(in: NSRange(location: 0, length: 3), changeInLength: 3)
        XCTAssertEqual(model.carets[1].ins, 8)
    }

    func testExpandSelection() {
        let (host, model) = setup("#f(\"a|b\", c)")
        _ = model.run("select.expand")
        XCTAssertEqual(render(host, model), "#f(\"[ab]\", c)")
        _ = model.run("select.expand")
        XCTAssertEqual(render(host, model), "#f([\"ab\"], c)")
        _ = model.run("select.expand")
        XCTAssertEqual(render(host, model), "#f([\"ab\", c])")
        _ = model.run("select.shrink")
        XCTAssertEqual(render(host, model), "#f([\"ab\"], c)")
    }

    func testCopyPasteAndKill() {
        let (host, model) = setup("a|b\ncd")
        _ = model.run("edit.copy")
        XCTAssertEqual(host.clipboard, "ab\n")
        _ = model.run("edit.cut")
        XCTAssertEqual(host.string, "cd")
        let (h2, m2) = setup("x|y\nzz")
        _ = m2.run("edit.kill-line")
        XCTAssertEqual(h2.string, "x\nzz")
        _ = m2.run("edit.transpose")
        XCTAssertEqual(h2.string, "x\nzz")
    }

    func testCaseAndBracket() {
        run("a|bc def", "edit.upcase-word", expect: "aBC| def")
        run("|(ab {c})", "goto.bracket", expect: "(ab {c}|)")
        run("(ab {c})|", "goto.bracket", expect: "|(ab {c})")
        XCTAssertEqual(EditorModel.matchingBracket("(a[b])" as NSString, 0), 5)
    }

    func testSnippet() {
        let (plain, stop) = Snippet.expand("#figure(${1:body}, caption: [$2])$0")
        XCTAssertEqual(plain, "#figure(body, caption: [])")
        XCTAssertEqual(stop?.0, 8)
        XCTAssertEqual(stop?.1, 4)
    }
}

final class VimTests: XCTestCase {
    func vim(_ start: String, _ keys: String, file: StaticString = #filePath, line: UInt = #line) -> (MemoryHost, EditorModel, VimEngine) {
        let (host, model) = setup(start)
        let v = VimEngine(model: model)
        for k in VimTests.split(keys) {
            if !v.handle(k) {
                // the text view types it
                let p = model.primary.ins
                let t = k == "<CR>" ? "\n" : k == "<BS>" ? "" : k
                let r = k == "<BS>" ? NSRange(location: max(0, p - 1), length: p > 0 ? 1 : 0) : NSRange(location: p, length: 0)
                host.replace(r, with: t)
                model.textChanged(in: NSRange(location: r.location, length: (t as NSString).length), changeInLength: (t as NSString).length - r.length)
                model.primaryChanged(ins: r.location + (t as NSString).length, bound: r.location + (t as NSString).length)
            }
        }
        return (host, model, v)
    }

    static func split(_ keys: String) -> [String] {
        var out: [String] = []
        var i = keys.startIndex
        while i < keys.endIndex {
            if keys[i] == "<", let close = keys[i...].firstIndex(of: ">"), keys.distance(from: i, to: close) > 1 {
                out.append(String(keys[i...close]))
                i = keys.index(after: close)
            } else {
                out.append(String(keys[i]))
                i = keys.index(after: i)
            }
        }
        return out
    }

    func check(_ start: String, _ keys: String, _ expect: String, file: StaticString = #filePath, line: UInt = #line) {
        let (host, model, _) = vim(start, keys)
        XCTAssertEqual(render(host, model), expect, file: file, line: line)
    }

    func testMotions() {
        check("|hello world\nfoo", "w", "hello |world\nfoo")
        check("|hello world\nfoo", "2w", "hello world\n|foo")
        check("|hello world", "e", "hell|o world")
        check("hello |world", "b", "|hello world")
        check("|abc", "$", "ab|c")
        check("  ab|c", "^", "  |abc")
        check("  ab|c", "0", "|  abc")
        check("a|bc\ndef\nghi", "jj", "abc\ndef\ng|hi")
        check("abc\ndef\ng|hi", "gg", "|abc\ndef\nghi")
        check("|abc\ndef\nghi", "G", "abc\ndef\n|ghi")
        check("|abc\ndef\nghi", "2G", "abc\n|def\nghi")
        check("|a(b)c", "fb", "a(|b)c")
        check("|a(b)c", "tb", "a|(b)c")
        check("|a,b,c", "f,;", "a,b|,c")
        check("|f(a, {b})", "%", "f(a, {b}|)")
        check("|one\ntwo\n\nthree", "}", "one\ntwo\n|\nthree")
        check("long lin|e\nab", "j", "long line\na|b")
    }

    func testOperators() {
        check("|hello world", "dw", "|world")
        check("hello |world", "dw", "hello| ")
        check("|one two three", "d2w", "|three")
        check("|one two three", "2dw", "|three")
        check("|hello world", "cwbye<Esc>", "by|e world")
        check("a|bc\ndef\nghi", "dd", "|def\nghi")
        check("abc\ndef\ng|hi", "dd", "abc\n|def")
        check("a|bc\ndef\nghi", "2dd", "|ghi")
        check("a|bc\ndef", "dj", "|")
        check("a|bcdef", "x", "a|cdef")
        check("a|bcdef", "3x", "a|ef")
        check("ab|cdef", "D", "a|b")
        check("ab|cdef", "Cxy<Esc>", "abx|y")
        check("f(a|, b)", "di(", "f(|)")
        check("f(a|, b)", "da(", "|f")
        check("say \"hi |there\" now", "ci\"yo<Esc>", "say \"y|o\" now")
        check("foo b|ar baz", "daw", "foo |baz")
        check("foo b|ar baz", "diw", "foo | baz")
        check("a|bc", "~", "aB|c")
        check("a|bc def", "gUiw", "|ABC def")
        check("  a|b\ncd", ">>", "    |ab\ncd")
        check("    a|b", "<<", "  |ab")
    }

    func testYankPut() {
        check("a|bc\ndef", "yyp", "abc\n|abc\ndef")
        check("a|bc\ndef", "yyP", "|abc\nabc\ndef")
        check("a|bc\ndef", "ddp", "def\n|abc")
        check("|abc", "ylp", "a|abc")
        check("|abc def", "yw$p", "abc defabc| ")
        let (host, _, _) = vim("|abc", "\"+yy")
        XCTAssertEqual(host.clipboard, "abc\n")
        check("|abc", "\"ayl\"bylx\"ap", "b|ac")
    }

    func testInsertModes() {
        check("a|bc", "iX<Esc>", "a|Xbc")
        check("a|bc", "aX<Esc>", "ab|Xc")
        check("  a|bc", "IX<Esc>", "  |Xabc")
        check("a|bc", "AX<Esc>", "abc|X")
        check("  a|bc", "oX<Esc>", "  abc\n  |X")
        check("a|bc", "OX<Esc>", "|X\nabc")
        check("a|bc", "3ix<Esc>", "axx|xbc")
        check("|abc", "Rxy<Esc>", "x|yc")
        check("a|bc", "rX", "a|Xc")
        check("a|bc\n  def", "J", "abc| def")
    }

    func testRepeatAndUndo() {
        check("|a b c d", "dw.", "|c d")
        check("|a\nb\nc", "A;<Esc>j.", "a;\nb|;\nc")
        check("|a b c d", "dw3.", "|")
        let (host, model, v) = vim("|abc def", "dw")
        XCTAssertEqual(host.string, "def")
        v.handle("u")
        XCTAssertEqual(host.string, "abc def")
        v.handle("<C-r>")
        XCTAssertEqual(host.string, "def")
        _ = model
    }

    func testUndoSelectionStaysNormal() {
        // NSTextView selects the text an undo restores; Vim stays in normal mode
        let (host, model, v) = vim("|abc", "x")
        XCTAssertEqual(host.string, "bc")
        host.undoSelects = { ins, bound in v.selectionChanged(ins: ins, bound: bound) }
        v.handle("u")
        XCTAssertEqual(host.string, "abc")
        XCTAssertEqual(v.mode, .normal)
        XCTAssertEqual(model.primary.ins, model.primary.bound)
    }

    func testVisual() {
        check("|abc def", "vlld", "| def")
        check("a|bc\ndef\nghi", "Vjd", "|ghi")
        check("|abc def", "veU", "|ABC def")
        check("|abc def", "vey$p", "abc defab|c")
        check("a|bc\ndef", "Vj>", "  |abc\n  def")
        check("f(a|, b)", "vi(d", "f(|)")
        let (_, _, v) = vim("|abc", "v")
        XCTAssertEqual(v.mode, .visual)
        XCTAssertEqual(v.status, "-- VISUAL --")
        v.handle("<Esc>")
        XCTAssertEqual(v.mode, .normal)
    }

    func testSearch() {
        check("|foo bar foo baz", "/foo<CR>", "foo bar |foo baz")
        check("|foo bar foo baz", "/foo<CR>n", "|foo bar foo baz")
        check("foo bar |foo baz", "?bar<CR>", "foo |bar foo baz")
        check("|foo bar foo", "*", "foo bar |foo")
        check("|ab\ncd\nef", ":3<CR>", "ab\ncd\n|ef")
    }

    func testExCommands() {
        var wrote = 0, quit = 0
        let (host, model) = setup("|cat cat\ndog cat")
        let v = VimEngine(model: model)
        v.onWrite = { wrote += 1 }
        v.onQuit = { _ in quit += 1 }
        for k in VimTests.split(":%s/cat/cow/g<CR>") { v.handle(k) }
        XCTAssertEqual(host.string, "cow cow\ndog cow")
        for k in VimTests.split("gg:s/cow/(&)/<CR>") { v.handle(k) }
        XCTAssertEqual(host.string, "(cow) cow\ndog cow")
        for k in VimTests.split(":wq<CR>") { v.handle(k) }
        XCTAssertEqual(wrote, 1)
        XCTAssertEqual(quit, 1)
        for k in VimTests.split(":bogus<CR>") { v.handle(k) }
        XCTAssertTrue(v.status.hasPrefix("E492"))
        for k in VimTests.split(":2,2s/\\(d\\)og/\\1ig/<CR>") { v.handle(k) }
        XCTAssertEqual(host.string, "(cow) cow\ndig cow")
    }

    func testIncrement() {
        check("x |9 y", "<C-a>", "x 1|0 y")
        check("|x 5 y", "3<C-x>", "x |2 y")
    }
}

final class HighlighterTests: XCTestCase {
    func styles(_ s: String) -> [(String, TypstStyle)] {
        TypstHighlighter.highlight(s).map { ((s as NSString).substring(with: $0.range), $0.style) }
    }

    func has(_ s: String, _ piece: String, _ st: TypstStyle, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(styles(s).contains { $0.0 == piece && $0.1 == st }, "\(piece) as \(st) in \(styles(s))", file: file, line: line)
    }

    func testMarkup() {
        has("= Heading\ntext", "= Heading", .heading)
        has("- item", "-", .listMarker)
        has("12. item", "12.", .listMarker)
        has("/ Term: def", "Term", .term)
        has("some *bold* text", "*bold*", .strong)
        has("some _emph_ text", "_emph_", .emph)
        has("see <intro> and @intro", "<intro>", .label)
        has("see <intro> and @intro.", "@intro", .ref)
        has("a // note\nb", "// note", .comment)
        has("a /* x /* y */ z */ b", "/* x /* y */ z */", .comment)
        has("go to https://typst.app.", "https://typst.app", .url)
        has("a \\# b", "\\#", .escape)
        has("`code` here", "`code`", .raw)
        has("```rust\nfn main() {}\n```\nafter", "```rust\nfn main() {}\n```", .rawBlock)
        has("a -- b --- c ~ d", "---", .shorthand)
        XCTAssertFalse(styles("snake_case_word").contains { $0.1 == .emph })
    }

    func testCode() {
        has("#let x = 1pt", "#", .hash)
        has("#let x = 1pt", "let", .keyword)
        has("#let x = 1pt", "1pt", .number)
        has("#set text(size: 12pt)", "text", .function)
        has("#set text(lang: \"en\")", "\"en\"", .string)
        has("#image(\"a.png\", width: 50%)", "50%", .number)
        has("#if x == none [a] else [b]", "none", .constant)
        has("#figure[*bold*]", "*bold*", .strong)
        has("#f(x).at(0)", ".at", .function)
        has("#{ let y = (1, 2) }", "let", .keyword)
        has("#context here()", "context", .keyword)
    }

    func testMath() {
        let s = "$ sum_(i=0)^n alpha.alt + f(x) $"
        has(s, "$ sum_(i=0)^n alpha.alt + f(x) $", .math)
        has(s, "sum", .mathSymbol)
        has(s, "alpha.alt", .mathSymbol)
        has(s, "f", .function)
        has(s, "^", .operator)
        has(s, "$", .mathDelim)
        has("$x$ and *b*", "*b*", .strong)
    }

    func testRangesInBounds() {
        let samples = ["#let", "= ", "*unclosed", "$unclosed", "#f(", "```", "#\"", "`", "/* open", "#f[x", "😀 *b* 😀"]
        for s in samples {
            for r in TypstHighlighter.highlight(s) {
                XCTAssertLessThanOrEqual(NSMaxRange(r.range), (s as NSString).length, s)
                XCTAssertGreaterThan(r.range.length, 0, s)
            }
        }
    }
}

final class SearchCompletionTests: XCTestCase {
    func testProjectSearch() throws {
        let dir = NSTemporaryDirectory() + "plars-search-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dir + "/.git", withIntermediateDirectories: true)
        try "Hello world\n  hello again".write(toFile: dir + "/main.typ", atomically: true, encoding: .utf8)
        try "hello".write(toFile: dir + "/sub/notes.md", atomically: true, encoding: .utf8)
        try "hello".write(toFile: dir + "/.git/config.toml", atomically: true, encoding: .utf8)
        try "hello".write(toFile: dir + "/image.png", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let files = ProjectSearch.files(root: dir)
        XCTAssertEqual(files.map { Paths.relative($0, to: dir) }, ["main.typ", "sub/notes.md"])
        let re = try XCTUnwrap(ProjectSearch.pattern("hello", matchCase: false, wholeWord: true, regex: false))
        let r = ProjectSearch.search(re, in: files) { try? String(contentsOfFile: $0, encoding: .utf8) }
        XCTAssertEqual(r.total, 3)
        XCTAssertEqual(r.summary, "3 results in 2 files")
        let second = r.files[0].hits[1]
        XCTAssertEqual(second.line, 1)
        XCTAssertEqual(second.start, 2)
        XCTAssertEqual(second.before, "")
        XCTAssertEqual(second.match, "hello")
        XCTAssertEqual(second.after, " again")

        let cs = try XCTUnwrap(ProjectSearch.pattern("hello", matchCase: true, wholeWord: false, regex: false))
        XCTAssertEqual(ProjectSearch.search(cs, in: files) { try? String(contentsOfFile: $0, encoding: .utf8) }.total, 2)
        XCTAssertThrowsError(try ProjectSearch.pattern("(", matchCase: true, wholeWord: false, regex: true))
        XCTAssertNil(try ProjectSearch.pattern("", matchCase: true, wholeWord: false, regex: true))

        let rx = try XCTUnwrap(ProjectSearch.pattern("(h)ello", matchCase: true, wholeWord: false, regex: true))
        XCTAssertEqual(ProjectSearch.replace("hello hello", rx, with: "$1i", regex: true).0, "hi hi")
        let lit = try XCTUnwrap(ProjectSearch.pattern("a.b", matchCase: true, wholeWord: false, regex: false))
        XCTAssertEqual(ProjectSearch.replace("a.b axb", lit, with: "$0", regex: false).0, "$0 axb")
    }

    /// Symlinks: a loop used to make the walk explode, a linked file was
    /// listed (and so replaced) twice, a link to ~ walked the home folder.
    func testProjectFilesAndSymlinks() throws {
        let dir = Paths.canonical(NSTemporaryDirectory()) + "/plars-links-\(UUID().uuidString)"
        let outside = dir + "-outside"
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(atPath: dir)
            try? fm.removeItem(atPath: outside)
        }
        try "a".write(toFile: dir + "/main.typ", atomically: true, encoding: .utf8)
        try "b".write(toFile: dir + "/sub/b.typ", atomically: true, encoding: .utf8)
        try "c".write(toFile: outside + "/secret.typ", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: dir + "/sub/loop", withDestinationPath: "..")
        try fm.createSymbolicLink(atPath: dir + "/sub/loop2", withDestinationPath: dir)
        try fm.createSymbolicLink(atPath: dir + "/alias.typ", withDestinationPath: dir + "/main.typ")
        try fm.createSymbolicLink(atPath: dir + "/away", withDestinationPath: outside)
        try Data(count: ProjectSearch.maxFileSize + 1).write(to: URL(fileURLWithPath: dir + "/huge.csv"))

        let files = ProjectSearch.files(root: dir).map { Paths.relative($0, to: dir) }
        // alias.typ sorts first, so it stands for main.typ
        XCTAssertEqual(files, ["alias.typ", "sub/b.typ"])

        // replacing twice through two paths would double this
        let re = try XCTUnwrap(ProjectSearch.pattern("b", matchCase: true, wholeWord: false, regex: false))
        XCTAssertEqual(ProjectSearch.replace("abc", re, with: "bb", regex: false).0, "abbc")
    }

    /// An empty match would put the replacement between every two characters.
    func testReplaceSkipsEmptyMatches() throws {
        let re = try XCTUnwrap(ProjectSearch.pattern("x*", matchCase: true, wholeWord: false, regex: true))
        let (out, n) = ProjectSearch.replace("axxb", re, with: "-", regex: true)
        XCTAssertEqual(out, "a-b")
        XCTAssertEqual(n, 1)
        XCTAssertEqual(ProjectSearch.search(re, in: ["f"]) { _ in "axxb" }.total, 1)
    }

    func testCompletion() {
        let items = CompletionItem.parse(JSON.parse("""
        {"items": [
          {"label": "text", "sortText": "b", "kind": 3, "detail": "Customizes the look and layout of text in a variety of ways and more and more"},
          {"label": "table", "sortText": "a", "kind": 3},
          {"label": "context", "sortText": "c", "kind": 14, "insertText": "context ${1}", "insertTextFormat": 2}
        ]}
        """)!)
        XCTAssertEqual(items.map(\.label), ["table", "text", "context"])
        XCTAssertEqual(CompletionItem.filter(items, word: "te").map(\.label), ["text", "context"])
        XCTAssertEqual(items[1].detail.count, 58)
        XCTAssertTrue(items[1].detail.hasSuffix("…"))

        let text = "#te" as NSString
        let ins = items[1].insertion(in: text, wordStart: 1, cursor: 3)
        XCTAssertEqual(ins.text, "text")
        XCTAssertEqual(ins.range, NSRange(location: 1, length: 2))

        let edit = CompletionItem(JSON.parse("""
        {"label": "x", "textEdit": {"newText": "text", "range": {"start": {"line": 0, "character": 1}, "end": {"line": 0, "character": 2}}}}
        """)!)
        // typed on while the list was open: replaced too
        XCTAssertEqual(edit.insertion(in: text, wordStart: 1, cursor: 3).range, NSRange(location: 1, length: 2))
        XCTAssertEqual(CompletionItem.wordStart(in: "#set text-fo" as NSString, at: 12), 5)
        XCTAssertEqual(Hover.contents(JSON.parse(#"{"contents": [{"value": "a"}, "b"]}"#)!), "a\n\nb")
    }

    func testProblemsAndOutline() {
        let diags: [String: [JSON]] = [
            "/p/b.typ": [JSON.parse(#"{"range": {"start": {"line": 3, "character": 1}, "end": {"line": 3, "character": 2}}, "message": "w", "severity": 2}"#)!],
            "/p/a.typ": [JSON.parse(#"{"range": {"start": {"line": 5, "character": 0}, "end": {"line": 5, "character": 2}}, "message": "e2"}"#)!,
                         JSON.parse(#"{"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 2}}, "message": "e1", "severity": 1}"#)!],
        ]
        XCTAssertEqual(Problem.sorted(diags).map(\.message), ["e1", "e2", "w"])
        XCTAssertEqual(Problem.counts(diags).0, 2)
        XCTAssertEqual(Problem.counts(diags).1, 1)
        XCTAssertEqual(Problem.summary(Problem.sorted(diags)), "2 errors, 1 warning")

        let outline = OutlineItem.flatten(JSON.parse("""
        [{"name": "Intro", "range": {"start": {"line": 0, "character": 0}}, "children": [
          {"name": "Sub", "selectionRange": {"start": {"line": 4, "character": 2}}}]}]
        """)!.arr)
        XCTAssertEqual(outline.map(\.name), ["Intro", "Sub"])
        XCTAssertEqual(outline[1].depth, 1)
        XCTAssertEqual(outline[1].line, 4)
    }
}
