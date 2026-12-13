import XCTest
import PlarsKit
@testable import PlarsCore

final class TypstCoreTests: XCTestCase {
    func testCompileRenderAndJump() throws {
        let dir = NSTemporaryDirectory() + "plars-core-swift-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let root = Paths.canonical(dir)
        let main = root + "/main.typ"
        try "#set page(width: 200pt, height: 100pt)\nHello *world* 😀\n#pagebreak()\nTwo".write(toFile: main, atomically: true, encoding: .utf8)
        let r = try XCTUnwrap(Renderer())
        guard case let .compiled(pages, _) = r.compile(root: root, main: main, overlay: [:]) else { return XCTFail("didn't compile") }
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].width.rounded(), 200)
        XCTAssertEqual(pages[0].hash.count, 32)
        let bmp = try XCTUnwrap(r.render(page: 0, pixelPerPt: 2))
        XCTAssertEqual(bmp.width, 400)
        XCTAssertEqual(bmp.rgba.count, 400 * 200 * 4)
        XCTAssertNil(r.render(page: 5, pixelPerPt: 1))
        // a tile is the same pixels as that part of the whole page
        let tile = try XCTUnwrap(r.renderRegion(page: 0, pixelPerPt: 2, x: 100, y: 50, width: 64, height: 32))
        XCTAssertEqual(tile.width, 64)
        XCTAssertEqual(tile.rgba.count, 64 * 32 * 4)
        let row = 60, offset = ((row - 50) * 64) * 4, whole = (row * 400 + 100) * 4
        XCTAssertEqual(tile.rgba[offset..<offset + 64 * 4], bmp.rgba[whole..<whole + 64 * 4])
        XCTAssertNil(r.renderRegion(page: 0, pixelPerPt: 2, x: -1, y: 0, width: 10, height: 10))
        XCTAssertNil(r.renderRegion(page: 0, pixelPerPt: 2, x: 0, y: 0, width: 0, height: 10))

        let spots = r.cursor(path: main, line: 1, column: 2)
        XCTAssertFalse(spots.isEmpty)
        let jump = r.click(page: 0, x: spots[0].x + 3, y: spots[0].y + 5)
        guard case let .source(path, line, _) = jump else { return XCTFail("\(jump)") }
        XCTAssertEqual(path, main)
        XCTAssertEqual(line, 1)

        // unsaved text wins over the file; errors say where
        guard case let .failed(errors) = r.compile(root: root, main: main, overlay: [main: "#nope()"]) else { return XCTFail() }
        XCTAssertTrue(errors[0].hasPrefix("main.typ:1: "), errors[0])
    }

    func testMarkdownHTML() {
        let html = TypstCore.markdownHTML("# Title\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] done\n")
        XCTAssertTrue(html.contains("<h1>Title</h1>"))
        XCTAssertTrue(html.contains("<table>"))
        XCTAssertTrue(html.contains("checkbox"))
    }

    func testSymbolsAndSnippets() {
        let syms = TypstCore.symbols()
        XCTAssertTrue(syms.contains { $0.name == "sym.arrow.r.long" && $0.glyph == "⟶" && $0.kind == "Arrows" })
        XCTAssertTrue(syms.contains { $0.kind == "Emoji" })
        XCTAssertEqual(TypstCore.symbolSnippet(text: "Hello world", offset: 6, name: "sym.arrow.r", glyph: "→"), "#sym.arrow.r;")
        // offsets are UTF-16: after an emoji (2 units)
        XCTAssertEqual(TypstCore.symbolSnippet(text: "$😀 $", offset: 3, name: "sym.arrow.r", glyph: "→"), "arrow.r")
        XCTAssertNil(TypstCore.checkSpec("@preview/cetz:0.3.0"))
        XCTAssertNotNil(TypstCore.checkSpec("cetz"))
        XCTAssertEqual(TypstCore.typstVersion, "0.15.1")
    }
}
