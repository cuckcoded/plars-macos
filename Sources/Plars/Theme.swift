import AppKit
import PlarsKit

/// Editor colour schemes (GtkSourceView's style schemes in the original).
struct EditorTheme {
    struct Style {
        var color: NSColor?
        var bold = false
        var italic = false
        var underline = false
        var background: NSColor?
    }

    let id: String
    let name: String
    let dark: Bool
    let background: NSColor
    let foreground: NSColor
    let currentLine: NSColor
    let selection: NSColor
    let gutterText: NSColor
    let styles: [TypstStyle: Style]

    static func palette(id: String, name: String, dark: Bool, bg: UInt32, fg: UInt32, line: UInt32, sel: UInt32,
                        gutter: UInt32, comment: UInt32, keyword: UInt32, function: UInt32, string: UInt32,
                        number: UInt32, heading: UInt32, markup: UInt32, special: UInt32, math: UInt32) -> EditorTheme {
        let c = { (h: UInt32) in NSColor(hex: h) }
        let styles: [TypstStyle: Style] = [
            .comment: Style(color: c(comment), italic: true),
            .heading: Style(color: c(heading), bold: true),
            .strong: Style(bold: true),
            .emph: Style(italic: true),
            .raw: Style(color: c(string)),
            .rawBlock: Style(color: c(string)),
            .listMarker: Style(color: c(markup), bold: true),
            .term: Style(bold: true),
            .label: Style(color: c(special)),
            .ref: Style(color: c(special), underline: true),
            .url: Style(color: c(function), underline: true),
            .escape: Style(color: c(special)),
            .shorthand: Style(color: c(special)),
            .hash: Style(color: c(keyword)),
            .keyword: Style(color: c(keyword), bold: true),
            .function: Style(color: c(function)),
            .string: Style(color: c(string)),
            .number: Style(color: c(number)),
            .constant: Style(color: c(number)),
            .operator: Style(color: c(markup)),
            .math: Style(color: c(math)),
            .mathDelim: Style(color: c(keyword), bold: true),
            .mathSymbol: Style(color: c(function)),
        ]
        return EditorTheme(id: id, name: name, dark: dark, background: c(bg), foreground: c(fg),
                           currentLine: NSColor(hex: line), selection: NSColor(hex: sel), gutterText: c(gutter), styles: styles)
    }

    static let all: [EditorTheme] = [
        palette(id: "Adwaita", name: "Adwaita", dark: false, bg: 0xffffff, fg: 0x1e1e1e, line: 0xf3f3f5, sel: 0xb8d4f7,
                gutter: 0x9a9a9a, comment: 0x6f7377, keyword: 0x9141ac, function: 0x1c71d8, string: 0x26a269,
                number: 0xc64600, heading: 0x1a5fb4, markup: 0xa51d2d, special: 0x986a44, math: 0x0b7a75),
        palette(id: "Adwaita-dark", name: "Adwaita Dark", dark: true, bg: 0x1e1e1e, fg: 0xdeddda, line: 0x2a2a2e, sel: 0x2b4a73,
                gutter: 0x77767b, comment: 0x9a9996, keyword: 0xdc8add, function: 0x62a0ea, string: 0x8ff0a4,
                number: 0xffa348, heading: 0x99c1f1, markup: 0xf66151, special: 0xcdab8f, math: 0x5bc8af),
        palette(id: "classic", name: "Classic", dark: false, bg: 0xffffff, fg: 0x000000, line: 0xeeeeec, sel: 0xc6dbf4,
                gutter: 0x888a85, comment: 0x0000ff, keyword: 0xa52a2a, function: 0x008a8c, string: 0xff00ff,
                number: 0xff00ff, heading: 0x6a5acd, markup: 0xa020f0, special: 0x2e8b57, math: 0x008a8c),
        palette(id: "kate", name: "Kate", dark: false, bg: 0xffffff, fg: 0x1f1c1b, line: 0xf8f7f6, sel: 0x94caef,
                gutter: 0xa0a0a0, comment: 0x898887, keyword: 0x1f1c1b, function: 0x644a9b, string: 0xbf0303,
                number: 0xb08000, heading: 0x0057ae, markup: 0xca60ca, special: 0x006e28, math: 0x0057ae),
        palette(id: "solarized-light", name: "Solarized Light", dark: false, bg: 0xfdf6e3, fg: 0x586e75, line: 0xeee8d5, sel: 0xe2dcc8,
                gutter: 0x93a1a1, comment: 0x93a1a1, keyword: 0x859900, function: 0x268bd2, string: 0x2aa198,
                number: 0xd33682, heading: 0xcb4b16, markup: 0xb58900, special: 0x6c71c4, math: 0x2aa198),
        palette(id: "solarized-dark", name: "Solarized Dark", dark: true, bg: 0x002b36, fg: 0x93a1a1, line: 0x073642, sel: 0x1a4a56,
                gutter: 0x586e75, comment: 0x586e75, keyword: 0x859900, function: 0x268bd2, string: 0x2aa198,
                number: 0xd33682, heading: 0xcb4b16, markup: 0xb58900, special: 0x6c71c4, math: 0x2aa198),
        palette(id: "cobalt", name: "Cobalt", dark: true, bg: 0x002240, fg: 0xffffff, line: 0x00182e, sel: 0x0d3963,
                gutter: 0x627a91, comment: 0x0088ff, keyword: 0xff9d00, function: 0xffdd00, string: 0x3ad900,
                number: 0xff628c, heading: 0xffc600, markup: 0xff9d00, special: 0x80ffbb, math: 0x9effff),
        palette(id: "oblivion", name: "Oblivion", dark: true, bg: 0x2e3436, fg: 0xd3d7cf, line: 0x3b4245, sel: 0x4a5a6a,
                gutter: 0x888a85, comment: 0x888a85, keyword: 0xffffff, function: 0x729fcf, string: 0xedd400,
                number: 0xce5c00, heading: 0x8ae234, markup: 0xad7fa8, special: 0xfcaf3e, math: 0x73d216),
        palette(id: "tango", name: "Tango", dark: false, bg: 0xffffff, fg: 0x2e3436, line: 0xf0f0ee, sel: 0xc6dbf4,
                gutter: 0x888a85, comment: 0x204a87, keyword: 0xa40000, function: 0x3465a4, string: 0x4e9a06,
                number: 0xad7fa8, heading: 0x5c3566, markup: 0xce5c00, special: 0x8f5902, math: 0x4e9a06),
    ]

    /// The scheme `id` from Preferences; "auto" follows the system's appearance.
    static func named(_ id: String, dark: Bool) -> EditorTheme {
        if id != "auto", let t = all.first(where: { $0.id == id }) { return t }
        return all.first { $0.id == (dark ? "Adwaita-dark" : "Adwaita") }!
    }

    static var choices: [(String, String)] {
        [("auto", "Follow system (Adwaita)")] + all.map { ($0.id, $0.name) }
    }
}

extension NSApplication {
    var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

/// The editor font from Preferences ("Monospace" is the system's monospaced font).
func editorFont(_ settings: SettingsData, size: CGFloat? = nil) -> NSFont {
    let sz = size ?? CGFloat(settings.fontSize)
    let family = settings.fontFamily
    if family.isEmpty || family.lowercased() == "monospace" {
        return .monospacedSystemFont(ofSize: sz, weight: .regular)
    }
    return NSFont(name: family, size: sz)
        ?? NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: sz)
        ?? .monospacedSystemFont(ofSize: sz, weight: .regular)
}

func withTraits(_ font: NSFont, bold: Bool, italic: Bool) -> NSFont {
    var traits: NSFontTraitMask = []
    if bold { traits.insert(.boldFontMask) }
    if italic { traits.insert(.italicFontMask) }
    if traits.isEmpty { return font }
    let converted = NSFontManager.shared.convert(font, toHaveTrait: traits)
    if italic && !NSFontManager.shared.traits(of: converted).contains(.italicFontMask) {
        // monospaced system font has no italic: slant it
        let d = converted.fontDescriptor.withMatrix(AffineTransform(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0))
        return NSFont(descriptor: d, size: font.pointSize) ?? converted
    }
    return converted
}
