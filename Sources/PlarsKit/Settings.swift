import Foundation

/// Every setting, with Plars's defaults; saved as JSON (snake_case keys, as
/// in Plars for Linux).
public struct SettingsData: Codable, Equatable {
    public var styleScheme = "auto"
    public var fontFamily = "Monospace"
    public var fontSize = 12
    public var showLineNumbers = true
    public var highlightCurrentLine = true
    public var wrapText = true
    /// Legacy switch, migrated to `keymap = "vim"`.
    public var vimMode = false
    public var keymap = "default"
    public var autoSave = false
    public var tabWidth = 2
    public var tinymistPath = ""
    public var previewInvert = "never"
    /// "tinymist" (its web preview) or "bitmap" (the built-in renderer).
    public var previewRenderer = "bitmap"
    public var followCursor = true
    public var partialRendering = true
    public var recentProjects: [String] = []
    /// Typst Universe package names.
    public var bookmarks: [String] = []
    /// Names of the sidebar tabs turned off, so new tabs show up.
    public var hiddenSidebarTabs: [String] = []
    public var showMinimap = true
    /// The Git panel, the sidebar's file colours and the editor's change bars.
    public var gitEnabled = true

    public init() {}

    enum CodingKeys: String, CodingKey {
        case styleScheme = "style_scheme", fontFamily = "font_family", fontSize = "font_size"
        case showLineNumbers = "show_line_numbers", highlightCurrentLine = "highlight_current_line"
        case wrapText = "wrap_text", vimMode = "vim_mode", keymap, autoSave = "auto_save", tabWidth = "tab_width"
        case tinymistPath = "tinymist_path", previewInvert = "preview_invert", previewRenderer = "preview_renderer"
        case followCursor = "follow_cursor", partialRendering = "partial_rendering"
        case recentProjects = "recent_projects", bookmarks, hiddenSidebarTabs = "hidden_sidebar_tabs"
        case showMinimap = "show_minimap", gitEnabled = "git_enabled"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SettingsData()
        func get<T: Decodable>(_ k: CodingKeys, _ def: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? def }
        styleScheme = try get(.styleScheme, d.styleScheme)
        fontFamily = try get(.fontFamily, d.fontFamily)
        fontSize = try get(.fontSize, d.fontSize)
        showLineNumbers = try get(.showLineNumbers, d.showLineNumbers)
        highlightCurrentLine = try get(.highlightCurrentLine, d.highlightCurrentLine)
        wrapText = try get(.wrapText, d.wrapText)
        vimMode = try get(.vimMode, d.vimMode)
        keymap = try get(.keymap, d.keymap)
        autoSave = try get(.autoSave, d.autoSave)
        tabWidth = try get(.tabWidth, d.tabWidth)
        tinymistPath = try get(.tinymistPath, d.tinymistPath)
        previewInvert = try get(.previewInvert, d.previewInvert)
        previewRenderer = try get(.previewRenderer, d.previewRenderer)
        followCursor = try get(.followCursor, d.followCursor)
        partialRendering = try get(.partialRendering, d.partialRendering)
        recentProjects = try get(.recentProjects, d.recentProjects)
        bookmarks = try get(.bookmarks, d.bookmarks)
        hiddenSidebarTabs = try get(.hiddenSidebarTabs, d.hiddenSidebarTabs)
        showMinimap = try get(.showMinimap, d.showMinimap)
        gitEnabled = try get(.gitEnabled, d.gitEnabled)
    }
}

/// Persistent settings. Changes are saved right away, then listeners hear
/// which key changed.
public final class Settings {
    public static let shared = Settings.load(path: Paths.join(Paths.configDir, "settings.json"))

    public let path: String
    public private(set) var data: SettingsData
    private var listeners: [(id: Int, f: (String) -> Void)] = []
    private var nextListener = 0

    public init(path: String, data: SettingsData) {
        self.path = path
        self.data = data
    }

    public static func load(path: String) -> Settings {
        var data = SettingsData()
        if let raw = FileManager.default.contents(atPath: path) {
            do {
                data = try JSONDecoder().decode(SettingsData.self, from: raw)
            } catch {
                // keep it: the next save would otherwise replace it with the defaults
                let bad = path + ".bad"
                FileHandle.standardError.write(Data("plars: can't read \(path) (\(error)); moved it to \(bad) and started with defaults\n".utf8))
                try? FileManager.default.removeItem(atPath: bad)
                try? FileManager.default.moveItem(atPath: path, toPath: bad)
            }
        }
        if data.vimMode {
            data.vimMode = false
            if data.keymap == "default" { data.keymap = "vim" }
        }
        return Settings(path: path, data: data)
    }

    /// Mutate one setting, persist, then notify listeners with `key`.
    public func set(_ key: String, _ f: (inout SettingsData) -> Void) {
        f(&data)
        save()
        for l in listeners { l.f(key) }
    }

    @discardableResult
    public func connect(_ f: @escaping (String) -> Void) -> Int {
        nextListener += 1
        listeners.append((nextListener, f))
        return nextListener
    }

    public func disconnect(_ id: Int) {
        listeners.removeAll { $0.id == id }
    }

    public func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try Files.writeAtomic(path, try enc.encode(data))
        } catch {
            FileHandle.standardError.write(Data("plars: could not save settings to \(path): \(error)\n".utf8))
        }
    }

    public func addRecent(_ folder: String) {
        set("recent_projects") { d in
            d.recentProjects.removeAll { $0 == folder }
            d.recentProjects.insert(folder, at: 0)
            if d.recentProjects.count > 10 { d.recentProjects.removeLast(d.recentProjects.count - 10) }
        }
    }

    public func removeRecent(_ folder: String) {
        set("recent_projects") { d in d.recentProjects.removeAll { $0 == folder } }
    }
}
