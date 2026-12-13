import Foundation
import CPlarsCore
import PlarsKit

/// Swift side of the Rust core (core/): the built-in Typst compiler and
/// renderer, Typst's symbols, and packages.
public enum TypstCore {
    static func take(_ p: UnsafeMutablePointer<CChar>?) -> String {
        guard let p else { return "" }
        defer { plars_string_free(p) }
        return String(cString: p)
    }

    static func json(_ p: UnsafeMutablePointer<CChar>?) -> JSON {
        JSON.parse(take(p)) ?? .null
    }

    public static var typstVersion: String { take(plars_typst_version()) }

    public struct Symbol: Equatable {
        /// e.g. `sym.arrow.r.long`
        public let name: String
        public let glyph: String
        public let kind: String
    }

    /// Kinds of symbols, for the Symbols tab's filter.
    public static let kinds = ["All", "Operators", "Arrows", "Greek", "Letters", "Punctuation", "Shapes", "Currency", "Spaces", "Other", "Emoji"]

    /// Every symbol of `sym` and `emoji` (takes a moment: build it once, in the background).
    public static func symbols() -> [Symbol] {
        json(plars_symbols()).arr.compactMap { v in
            guard let n = v["name"].string, let g = v["glyph"].string else { return nil }
            return Symbol(name: n, glyph: g, kind: v["kind"].str)
        }
    }

    /// How to write symbol `name` at UTF-16 offset `offset` of Typst source `text`:
    /// `#sym.arrow.r` in markup, `arrow.r` in math, `sym.arrow.r` in code, and the
    /// character itself in strings, raw text and comments.
    public static func symbolSnippet(text: String, offset: Int, name: String, glyph: String) -> String {
        take(plars_symbol_snippet(text, max(0, offset), name, glyph))
    }

    /// Markdown (a package README) as HTML.
    public static func markdownHTML(_ text: String) -> String { take(plars_markdown_html(text)) }

    /// Fetches a template and copies its template folder to `dest` (`typst init`). Blocks.
    public static func initTemplate(spec: String, dest: String) -> Result<Void, CoreError> {
        let r = json(plars_init_template(spec, dest))
        return r["ok"].bool == true ? .success(()) : .failure(CoreError(message: r["error"].string ?? "Couldn’t create the project"))
    }

    /// Downloads a package into Typst's package cache. Blocks.
    public static func obtainPackage(spec: String) -> Result<String, CoreError> {
        let r = json(plars_obtain_package(spec))
        if r["ok"].bool == true, let p = r["path"].string { return .success(p) }
        return .failure(CoreError(message: r["error"].string ?? "Couldn’t download \(spec)"))
    }

    /// Typst's package cache (downloads) and data folder (your own packages).
    public static func packageDirs() -> (cache: String?, data: String?) {
        let r = json(plars_package_dirs())
        return (r["cache"].string, r["data"].string)
    }

    /// nil if `spec` is a valid package spec, else why it isn't.
    public static func checkSpec(_ spec: String) -> String? {
        let s = take(plars_check_spec(spec))
        return s.isEmpty ? nil : s
    }

    public struct CoreError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }
}

/// A page of a compiled document.
public struct PageInfo: Equatable {
    public let width: Double
    public let height: Double
    /// Changes whenever the page looks different.
    public let hash: String
}

/// A rectangle on a page, in pt.
public struct Spot: Equatable {
    public var page: Int
    public var x: Double, y: Double, w: Double, h: Double
    public init(page: Int, x: Double, y: Double, w: Double, h: Double) {
        self.page = page
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    init(_ v: JSON) {
        self.init(page: v["page"].int ?? 0, x: v["x"].double ?? 0, y: v["y"].double ?? 0, w: v["w"].double ?? 0, h: v["h"].double ?? 0)
    }
}

public enum CompileResult: Equatable {
    case compiled([PageInfo], warnings: [String])
    /// The document failed to compile; the last good one stays.
    case failed([String])
}

public enum ClickJump: Equatable {
    case source(path: String, line: Int, column: Int)
    case url(String)
    case spot(Spot)
    case none
}

/// A rendered page: premultiplied RGBA.
public struct Bitmap {
    public let width: Int
    public let height: Int
    public let rgba: Data
}

/// The built-in renderer. Not thread-safe: use it from one serial queue
/// (`Renderer.queue`).
public final class Renderer {
    private let raw: OpaquePointer

    public init?() {
        guard let r = plars_renderer_new() else { return nil }
        raw = r
    }

    deinit { plars_renderer_free(raw) }

    /// Compiles `main` within `root`; `overlay` maps absolute paths to the text
    /// of open editor buffers, which win over the files on disk.
    public func compile(root: String, main: String, overlay: [String: String]) -> CompileResult {
        let ov = JSON(overlay.mapValues { JSON.string($0) }).serialized()
        let r = TypstCore.json(plars_compile(raw, root, main, ov))
        if r["ok"].bool == true {
            let pages = r["pages"].arr.map { PageInfo(width: $0["width"].double ?? 0, height: $0["height"].double ?? 0, hash: $0["hash"].str) }
            return .compiled(pages, warnings: r["warnings"].arr.compactMap(\.string))
        }
        let errors = r["errors"].arr.compactMap(\.string)
        return .failed(errors.isEmpty ? [r["error"].string ?? "Couldn’t compile"] : errors)
    }

    /// Rasterizes page `page` (0-based) of the last good document.
    /// The image may be smaller than asked for if that would be enormous
    /// (see `MAX_PIXELS` in render.rs); `width`/`height` say what it is.
    public func render(page: Int, pixelPerPt: Double) -> Bitmap? {
        Renderer.bitmap(plars_render(raw, page, pixelPerPt))
    }

    /// The `width`×`height` pixel rectangle at (`x`, `y`) of page `page` at
    /// `pixelPerPt`: one tile of a page too big to render whole.
    public func renderRegion(page: Int, pixelPerPt: Double, x: Int, y: Int, width: Int, height: Int) -> Bitmap? {
        guard x >= 0, y >= 0, width > 0, height > 0, let ux = UInt32(exactly: x), let uy = UInt32(exactly: y),
              let uw = UInt32(exactly: width), let uh = UInt32(exactly: height) else { return nil }
        return Renderer.bitmap(plars_render_region(raw, page, pixelPerPt, ux, uy, uw, uh))
    }

    /// Wraps Rust's buffer without copying it; it is freed with the Data.
    private static func bitmap(_ b: PlarsBitmap) -> Bitmap? {
        guard let data = b.data, b.len > 0 else {
            plars_bitmap_free(b)
            return nil
        }
        let rgba = Data(bytesNoCopy: data, count: b.len, deallocator: .custom { _, _ in plars_bitmap_free(b) })
        return Bitmap(width: Int(b.width), height: Int(b.height), rgba: rgba)
    }

    public func pageHash(_ page: Int) -> String { TypstCore.take(plars_page_hash(raw, page)) }

    /// Where a click at (`x`, `y`) pt on `page` leads.
    public func click(page: Int, x: Double, y: Double) -> ClickJump {
        let r = TypstCore.json(plars_click(raw, page, x, y))
        switch r["kind"].string {
        case "source": return .source(path: r["path"].str, line: r["line"].int ?? 0, column: r["column"].int ?? 0)
        case "url": return .url(r["url"].str)
        case "spot": return .spot(Spot(r))
        default: return .none
        }
    }

    /// Where the caret at (`line`, `column` in UTF-16 units) of `path` shows up.
    public func cursor(path: String, line: Int, column: Int) -> [Spot] {
        TypstCore.json(plars_cursor(raw, path, line, column)).arr.map(Spot.init)
    }
}
