import Foundation

/// Editor keymaps modelled on other editors. A keymap is a table of key
/// sequences (one or more chords, e.g. Emacs `C-x C-s`) bound to commands.
/// Commands named `win.*`/`app.*` are window/application actions; everything
/// else is an editor command.
///
/// The tables are written with `<Ctrl>`. On macOS that becomes Command, like
/// in other Mac apps, except in the Emacs keymap.
public struct KeyMods: OptionSet, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = KeyMods(rawValue: 1)
    public static let control = KeyMods(rawValue: 2)
    public static let option = KeyMods(rawValue: 4)
    public static let command = KeyMods(rawValue: 8)

    /// The app's main shortcut modifier.
    public static var primary: KeyMods {
        #if os(macOS)
        return .command
        #else
        return .control
        #endif
    }

    /// ⌃⌥⇧⌘, in the order macOS shows them.
    public var symbols: String {
        var s = ""
        if contains(.control) { s += "⌃" }
        if contains(.option) { s += "⌥" }
        if contains(.shift) { s += "⇧" }
        if contains(.command) { s += "⌘" }
        return s
    }
}

/// One key press: a key name as in the tables (lowercase, GDK names such as
/// `slash`, `bracketleft`, `page_down`, `f12`) and its modifiers.
public struct Chord: Hashable, CustomStringConvertible {
    public var key: String
    public var mods: KeyMods
    public init(_ key: String, _ mods: KeyMods = []) {
        self.key = key.lowercased()
        self.mods = mods
    }

    public var description: String { label }

    /// e.g. `⌘⇧K`, `F12`, `⌥↑`.
    public var label: String { mods.symbols + Chord.keyLabel(key) }

    public static func keyLabel(_ key: String) -> String {
        let names: [String: String] = [
            "up": "↑", "down": "↓", "left": "←", "right": "→", "return": "↩", "enter": "⌅", "tab": "⇥",
            "backspace": "⌫", "delete": "⌦", "escape": "⎋", "space": "Space", "page_up": "⇞", "page_down": "⇟",
            "home": "↖", "end": "↘", "slash": "/", "backslash": "\\", "bracketleft": "[", "bracketright": "]",
            "comma": ",", "period": ".", "semicolon": ";", "minus": "-", "equal": "=", "plus": "+", "grave": "`",
            "question": "?", "apostrophe": "'", "less": "<", "greater": ">", "colon": ":", "underscore": "_",
            "percent": "%", "asciicircum": "^", "exclam": "!", "at": "@", "numbersign": "#", "dollar": "$",
            "ampersand": "&", "asterisk": "*", "parenleft": "(", "parenright": ")", "braceleft": "{",
            "braceright": "}", "bar": "|", "quotedbl": "\"", "asciitilde": "~",
        ]
        if let n = names[key] { return n }
        if key.hasPrefix("f"), Int(key.dropFirst()) != nil { return key.uppercased() }
        return key.uppercased()
    }

    /// The key name for a typed character (`/` → `slash`).
    public static func keyName(forCharacter c: Character) -> String {
        let names: [Character: String] = [
            "/": "slash", "\\": "backslash", "[": "bracketleft", "]": "bracketright", ",": "comma",
            ".": "period", ";": "semicolon", "-": "minus", "=": "equal", "+": "plus", "`": "grave",
            "?": "question", "'": "apostrophe", "<": "less", ">": "greater", ":": "colon", "_": "underscore",
            "%": "percent", "^": "asciicircum", "!": "exclam", "@": "at", "#": "numbersign", "$": "dollar",
            "&": "ampersand", "*": "asterisk", "(": "parenleft", ")": "parenright", "{": "braceleft",
            "}": "braceright", "|": "bar", "\"": "quotedbl", "~": "asciitilde", " ": "space",
            "\r": "return", "\n": "return", "\t": "tab",
        ]
        if let n = names[c] { return n }
        return String(c).lowercased()
    }

    /// The character a key name stands for, if it is one (for menu key equivalents).
    public static func character(forKey key: String) -> String? {
        let names: [String: String] = [
            "slash": "/", "backslash": "\\", "bracketleft": "[", "bracketright": "]", "comma": ",",
            "period": ".", "semicolon": ";", "minus": "-", "equal": "=", "plus": "+", "grave": "`",
            "question": "?", "apostrophe": "'", "space": " ",
        ]
        if let c = names[key] { return c }
        if key.count == 1 { return key }
        return nil
    }

    /// Parses `<Ctrl><Shift>slash`. `ctrlIsCommand` turns `<Ctrl>` into Command.
    public static func parse(_ s: String, ctrlIsCommand: Bool) -> Chord {
        var mods: KeyMods = []
        var rest = Substring(s)
        while rest.hasPrefix("<"), let close = rest.firstIndex(of: ">") {
            let m = rest[rest.index(after: rest.startIndex)..<close].lowercased()
            switch m {
            case "ctrl", "control", "primary": mods.insert(ctrlIsCommand ? .command : .control)
            case "shift": mods.insert(.shift)
            case "alt", "option": mods.insert(.option)
            case "meta", "super", "cmd", "command": mods.insert(.command)
            default: break
            }
            rest = rest[rest.index(after: close)...]
        }
        var key = rest.lowercased()
        if key == "backspace" || key == "back_space" { key = "backspace" }
        return Chord(key, mods)
    }
}

public enum KeyLookup: Equatable {
    case command(String)
    case prefix
    case none
}

public struct Keymap {
    public let id: String
    public let name: String
    /// Modifier that turns a primary click into "add a caret here".
    public let addCursorClick: KeyMods
    /// Modifier that turns a primary-button drag into a block (column)
    /// selection; middle-button drags always do.
    public let boxDrag: KeyMods
    /// Whether Cmd+Click goes to the definition (Sublime uses it for carets).
    public let ctrlClickDefinition: Bool
    /// Whether `<Ctrl>` in the table means Command on macOS (false keeps
    /// Control, for Emacs).
    public let ctrlIsCommand: Bool
    public let vim: Bool
    let table: [(String, String)]

    /// The table with platform modifiers: (sequence, command).
    public var bindings: [([Chord], String)] {
        let toCommand: Bool
        #if os(macOS)
        toCommand = ctrlIsCommand
        #else
        toCommand = false
        #endif
        return table.map { keys, cmd in
            (keys.split(separator: " ").map { Chord.parse(String($0), ctrlIsCommand: toCommand) }, cmd)
        }
    }

    public func lookup(_ seq: [Chord]) -> KeyLookup {
        var prefix = false
        for (b, cmd) in bindings {
            if b == seq { return .command(cmd) }
            if b.count > seq.count, Array(b[0..<seq.count]) == seq { prefix = true }
        }
        return prefix ? .prefix : .none
    }

    /// The first binding of `cmd`, if any.
    public func keys(for cmd: String) -> [Chord]? {
        bindings.first { $0.1 == cmd }?.0
    }

    /// Bindings for display: (keys, command).
    public var displayBindings: [(String, String)] {
        bindings.map { seq, cmd in (seq.map(\.label).joined(separator: " "), cmd) }
    }

    /// The full accelerator table: action → single chords, base accelerators
    /// minus keys the keymap uses for something else, plus the keymap's own
    /// single-chord action bindings.
    public var accels: [(String, [Chord])] {
        let used = Set(bindings.map { $0.0[0] })
        #if os(macOS)
        let baseToCommand = true // Command on macOS even for Emacs, like Emacs for Mac
        #else
        let baseToCommand = false
        #endif
        var out: [(String, [Chord])] = Keymaps.baseAccels.map { action, keys in
            (action, keys.map { Chord.parse($0, ctrlIsCommand: baseToCommand) }.filter { !used.contains($0) })
        }
        for (seq, cmd) in bindings where (cmd.hasPrefix("win.") || cmd.hasPrefix("app.")) && seq.count == 1 {
            if let i = out.firstIndex(where: { $0.0 == cmd }) {
                out[i].1.append(seq[0])
            } else {
                out.append((cmd, [seq[0]]))
            }
        }
        return out
    }

    public func accel(for action: String) -> [Chord] {
        accels.first { $0.0 == action }?.1 ?? []
    }

    /// The action an accelerator chord runs.
    public func action(forAccel chord: Chord) -> String? {
        accels.first { $0.1.contains(chord) }?.0
    }
}

public enum Keymaps {
    /// Accelerators every keymap starts from.
    public static let baseAccels: [(String, [String])] = [
        ("win.open-file", ["<Ctrl>o"]),
        ("win.open-folder", ["<Ctrl><Shift>o"]),
        ("win.new-file", ["<Ctrl>n"]),
        ("win.save", ["<Ctrl>s"]),
        ("win.save-all", ["<Ctrl><Shift>s"]),
        ("win.close-tab", ["<Ctrl>w"]),
        ("win.find", ["<Ctrl>f"]),
        ("win.replace", ["<Ctrl>h"]),
        ("win.find-project", ["<Ctrl><Shift>f"]),
        ("win.format", ["<Ctrl><Shift>i"]),
        ("win.goto-definition", ["F12"]),
        ("win.toggle-sidebar", ["<Ctrl>b"]),
        ("win.toggle-panel", ["<Ctrl>j"]),
        ("win.toggle-preview", ["<Ctrl><Alt>p"]),
        ("win.export::pdf", ["<Ctrl>e"]),
        ("win.docs", ["F1"]),
        ("win.git", ["<Ctrl><Shift>g"]),
        ("win.zoom-in", ["<Ctrl>plus", "<Ctrl>equal"]),
        ("win.zoom-out", ["<Ctrl>minus"]),
        ("win.toggle-breakpoint", ["F9"]),
        ("win.debug-continue", ["F5"]),
        ("win.debug-stop", ["<Shift>F5"]),
        ("win.debug-next", ["F10"]),
        ("win.debug-in", ["F11"]),
        ("win.debug-out", ["<Shift>F11"]),
        ("win.next-tab", ["<Ctrl>Page_Down"]),
        ("win.prev-tab", ["<Ctrl>Page_Up"]),
        ("win.shortcuts", ["<Ctrl>question"]),
        ("app.preferences", ["<Ctrl>comma"]),
        ("app.quit", ["<Ctrl>q"]),
        ("app.new-window", ["<Ctrl><Shift>n"]),
    ]

    static let `default`: [(String, String)] = [
        ("<Ctrl>d", "cursor.add-next-match"),
        ("<Ctrl><Shift>l", "cursor.select-all-matches"),
        ("<Ctrl><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Alt>Down", "cursor.add-below"),
        ("<Ctrl><Shift>d", "line.duplicate"),
        ("<Ctrl><Shift>k", "line.delete"),
        ("<Alt>Up", "line.move-up"),
        ("<Alt>Down", "line.move-down"),
        ("<Ctrl>Return", "line.insert-below"),
        ("<Ctrl><Shift>Return", "line.insert-above"),
        ("<Ctrl>l", "line.select"),
        ("<Ctrl>slash", "comment.line"),
        ("<Ctrl><Shift>slash", "comment.block"),
        ("<Ctrl>bracketright", "edit.indent"),
        ("<Ctrl>bracketleft", "edit.outdent"),
        ("<Ctrl>m", "goto.bracket"),
        ("<Ctrl>g", "goto.line"),
        ("<Shift><Alt>Right", "select.expand"),
        ("<Shift><Alt>Left", "select.shrink"),
        ("<Ctrl>x", "edit.cut"),
        ("<Ctrl>c", "edit.copy"),
        ("<Ctrl>v", "edit.paste"),
        ("<Ctrl>z", "edit.undo"),
        ("<Ctrl><Shift>z", "edit.redo"),
    ]

    static let vscode: [(String, String)] = [
        // multiple cursors
        ("<Ctrl>d", "cursor.add-next-match"),
        ("<Ctrl>k <Ctrl>d", "cursor.skip-match"),
        ("<Ctrl><Shift>l", "cursor.select-all-matches"),
        ("<Ctrl>F2", "cursor.select-all-matches"),
        ("<Ctrl><Shift>Up", "cursor.add-above"),
        ("<Ctrl><Shift>Down", "cursor.add-below"),
        ("<Ctrl><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Alt>Down", "cursor.add-below"),
        ("<Shift><Alt>i", "cursor.line-ends"),
        ("<Ctrl>u", "cursor.undo"),
        // lines
        ("<Ctrl><Shift>k", "line.delete"),
        ("<Alt>Up", "line.move-up"),
        ("<Alt>Down", "line.move-down"),
        ("<Shift><Alt>Up", "line.copy-up"),
        ("<Shift><Alt>Down", "line.copy-down"),
        ("<Ctrl>Return", "line.insert-below"),
        ("<Ctrl><Shift>Return", "line.insert-above"),
        ("<Ctrl>l", "line.select"),
        ("<Ctrl>slash", "comment.line"),
        ("<Ctrl>k <Ctrl>c", "comment.line"),
        ("<Ctrl>k <Ctrl>u", "comment.line"),
        ("<Shift><Alt>a", "comment.block"),
        ("<Ctrl>bracketright", "edit.indent"),
        ("<Ctrl>bracketleft", "edit.outdent"),
        ("<Ctrl><Shift>backslash", "goto.bracket"),
        ("<Ctrl>g", "goto.line"),
        ("<Shift><Alt>Right", "select.expand"),
        ("<Shift><Alt>Left", "select.shrink"),
        ("<Ctrl>x", "edit.cut"),
        ("<Ctrl>c", "edit.copy"),
        ("<Ctrl>v", "edit.paste"),
        ("<Ctrl>z", "edit.undo"),
        ("<Ctrl>y", "edit.redo"),
        ("<Ctrl><Shift>z", "edit.redo"),
        // workbench
        ("<Ctrl>p", "win.open-file"),
        ("<Ctrl><Shift>e", "win.toggle-sidebar"),
        ("<Ctrl>grave", "win.toggle-panel"),
        ("<Ctrl>k v", "win.toggle-preview"),
        ("<Ctrl>k <Ctrl>s", "win.shortcuts"),
        ("<Ctrl>k <Ctrl>w", "win.close-tab"),
    ]

    static let jetbrains: [(String, String)] = [
        // multiple carets
        ("<Alt>j", "cursor.add-next-match"),
        ("<Shift><Alt>j", "cursor.undo"),
        ("<Ctrl><Shift><Alt>j", "cursor.select-all-matches"),
        ("<Ctrl><Shift><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Shift><Alt>Down", "cursor.add-below"),
        // editing
        ("<Ctrl>d", "line.duplicate"),
        ("<Ctrl>y", "line.delete"),
        ("<Shift><Alt>Up", "line.move-up"),
        ("<Shift><Alt>Down", "line.move-down"),
        ("<Ctrl><Shift>Up", "line.move-up"),
        ("<Ctrl><Shift>Down", "line.move-down"),
        ("<Shift>Return", "line.insert-below"),
        ("<Ctrl><Alt>Return", "line.insert-above"),
        ("<Ctrl><Shift>j", "line.join"),
        ("<Ctrl>slash", "comment.line"),
        ("<Ctrl><Shift>slash", "comment.block"),
        ("<Ctrl>w", "select.expand"),
        ("<Ctrl><Shift>w", "select.shrink"),
        ("<Ctrl><Shift>m", "goto.bracket"),
        ("<Ctrl>g", "goto.line"),
        ("<Ctrl>x", "edit.cut"),
        ("<Ctrl>c", "edit.copy"),
        ("<Ctrl>v", "edit.paste"),
        ("<Ctrl>z", "edit.undo"),
        ("<Ctrl><Shift>z", "edit.redo"),
        // IDE
        ("<Ctrl><Alt>l", "win.format"),
        ("<Ctrl>b", "win.goto-definition"),
        ("<Ctrl>r", "win.replace"),
        ("<Ctrl><Shift>r", "win.find-project"),
        ("<Ctrl>F4", "win.close-tab"),
        ("<Alt>1", "win.toggle-sidebar"),
        ("<Alt>4", "win.toggle-panel"),
        ("<Ctrl><Alt>s", "app.preferences"),
        ("<Ctrl>F8", "win.toggle-breakpoint"),
        ("<Shift>F9", "win.debug-continue"),
        ("F8", "win.debug-next"),
        ("F7", "win.debug-in"),
        ("<Shift>F8", "win.debug-out"),
        ("<Ctrl>F2", "win.debug-stop"),
    ]

    static let sublime: [(String, String)] = [
        ("<Ctrl>d", "cursor.add-next-match"),
        ("<Ctrl>k <Ctrl>d", "cursor.skip-match"),
        ("<Alt>F3", "cursor.select-all-matches"),
        ("<Ctrl><Shift>l", "cursor.split-lines"),
        ("<Shift><Alt>Up", "cursor.add-above"),
        ("<Shift><Alt>Down", "cursor.add-below"),
        ("<Ctrl>u", "cursor.undo"),
        ("<Ctrl><Shift>d", "line.duplicate"),
        ("<Ctrl><Shift>k", "line.delete"),
        ("<Ctrl><Shift>Up", "line.move-up"),
        ("<Ctrl><Shift>Down", "line.move-down"),
        ("<Ctrl>Return", "line.insert-below"),
        ("<Ctrl><Shift>Return", "line.insert-above"),
        ("<Ctrl>j", "line.join"),
        ("<Ctrl>l", "line.select"),
        ("<Ctrl>slash", "comment.line"),
        ("<Ctrl><Shift>slash", "comment.block"),
        ("<Ctrl>bracketright", "edit.indent"),
        ("<Ctrl>bracketleft", "edit.outdent"),
        ("<Ctrl>m", "goto.bracket"),
        ("<Ctrl><Shift>m", "select.expand"),
        ("<Ctrl><Shift>space", "select.expand"),
        ("<Ctrl>g", "goto.line"),
        ("<Ctrl>x", "edit.cut"),
        ("<Ctrl>c", "edit.copy"),
        ("<Ctrl>v", "edit.paste"),
        ("<Ctrl>z", "edit.undo"),
        ("<Ctrl>y", "edit.redo"),
        ("<Ctrl><Shift>z", "edit.redo"),
        ("<Ctrl>b", "win.export::pdf"),
        ("<Ctrl>p", "win.open-file"),
        ("<Ctrl>k <Ctrl>b", "win.toggle-sidebar"),
        ("<Ctrl>grave", "win.toggle-panel"),
        ("<Ctrl><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Alt>Down", "cursor.add-below"),
    ]

    static let emacs: [(String, String)] = [
        // motion (extends the region while the mark is active)
        ("<Ctrl>f", "move.right"),
        ("<Ctrl>b", "move.left"),
        ("<Ctrl>n", "move.down"),
        ("<Ctrl>p", "move.up"),
        ("<Ctrl>a", "move.line-start"),
        ("<Ctrl>e", "move.line-end"),
        ("<Alt>f", "move.word-right"),
        ("<Alt>b", "move.word-left"),
        ("<Ctrl>v", "move.page-down"),
        ("<Alt>v", "move.page-up"),
        ("<Alt><Shift>comma", "move.doc-start"),
        ("<Alt><Shift>period", "move.doc-end"),
        ("<Ctrl>l", "view.center"),
        ("<Alt>g g", "goto.line"),
        ("<Alt>g <Alt>g", "goto.line"),
        // editing
        ("<Ctrl>space", "mark.set"),
        ("<Ctrl>g", "mark.cancel"),
        ("<Ctrl>x h", "edit.select-all"),
        ("<Ctrl>x <Ctrl>x", "mark.exchange"),
        ("<Ctrl>d", "edit.delete-right"),
        ("<Alt>d", "edit.delete-word-right"),
        ("<Alt>BackSpace", "edit.delete-word-left"),
        ("<Ctrl>k", "edit.kill-line"),
        ("<Ctrl>w", "edit.cut"),
        ("<Alt>w", "edit.copy"),
        ("<Ctrl>y", "edit.paste"),
        ("<Ctrl>slash", "edit.undo"),
        ("<Ctrl><Shift>minus", "edit.undo"),
        ("<Ctrl>x u", "edit.undo"),
        ("<Ctrl><Shift>slash", "edit.redo"),
        ("<Ctrl><Alt>slash", "edit.redo"),
        ("<Ctrl>t", "edit.transpose"),
        ("<Ctrl>o", "line.open"),
        ("<Alt><Shift>6", "line.join-previous"),
        ("<Alt>semicolon", "comment.line"),
        ("<Ctrl>x <Ctrl>semicolon", "comment.line"),
        ("<Alt>u", "edit.upcase-word"),
        ("<Alt>l", "edit.downcase-word"),
        ("<Ctrl>x <Ctrl>u", "edit.upcase"),
        ("<Ctrl>x <Ctrl>l", "edit.downcase"),
        ("<Ctrl>x <Ctrl>t", "line.move-up"),
        // multiple-cursors.el
        ("<Ctrl><Shift>period", "cursor.add-next-match"),
        ("<Ctrl><Shift>comma", "cursor.undo"),
        ("<Ctrl>c <Ctrl><Shift>comma", "cursor.select-all-matches"),
        ("<Ctrl><Shift>c <Ctrl><Shift>c", "cursor.line-ends"),
        ("<Ctrl><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Alt>Down", "cursor.add-below"),
        // files & windows
        ("<Ctrl>x <Ctrl>s", "win.save"),
        ("<Ctrl>x s", "win.save-all"),
        ("<Ctrl>x <Ctrl>f", "win.open-file"),
        ("<Ctrl>x d", "win.open-folder"),
        ("<Ctrl>x k", "win.close-tab"),
        ("<Ctrl>x b", "win.next-tab"),
        ("<Ctrl>x <Ctrl>c", "app.quit"),
        ("<Ctrl>x <Ctrl>e", "win.export::pdf"),
        ("<Ctrl>x p", "win.toggle-preview"),
        ("<Ctrl>s", "win.find"),
        ("<Ctrl>r", "win.find"),
        ("<Alt><Shift>5", "win.replace"),
        ("<Ctrl><Alt>backslash", "win.format"),
        ("<Alt>period", "win.goto-definition"),
    ]

    /// Vim keys are handled by the Vim emulation; only bindings that Vim
    /// leaves free (Ctrl+Alt…) are added on top.
    static let vimTable: [(String, String)] = [
        ("<Ctrl><Alt>Up", "cursor.add-above"),
        ("<Ctrl><Alt>Down", "cursor.add-below"),
        ("<Ctrl><Alt>d", "cursor.add-next-match"),
        ("<Ctrl><Alt>l", "cursor.select-all-matches"),
        ("<Ctrl>slash", "comment.line"),
    ]

    public static let all: [Keymap] = [
        Keymap(id: "default", name: "Plars", addCursorClick: .option, boxDrag: [.shift, .option],
               ctrlClickDefinition: true, ctrlIsCommand: true, vim: false, table: Keymaps.default),
        Keymap(id: "vscode", name: "VS Code", addCursorClick: .option, boxDrag: [.shift, .option],
               ctrlClickDefinition: true, ctrlIsCommand: true, vim: false, table: vscode),
        Keymap(id: "jetbrains", name: "JetBrains", addCursorClick: [.option, .shift], boxDrag: .option,
               ctrlClickDefinition: true, ctrlIsCommand: true, vim: false, table: jetbrains),
        Keymap(id: "sublime", name: "Sublime Text", addCursorClick: KeyMods.primary, boxDrag: [],
               ctrlClickDefinition: false, ctrlIsCommand: true, vim: false, table: sublime),
        Keymap(id: "emacs", name: "Emacs", addCursorClick: .option, boxDrag: [],
               ctrlClickDefinition: true, ctrlIsCommand: false, vim: false, table: emacs),
        Keymap(id: "vim", name: "Vim", addCursorClick: .option, boxDrag: [],
               ctrlClickDefinition: true, ctrlIsCommand: true, vim: true, table: vimTable),
    ]

    public static func get(_ id: String) -> Keymap {
        all.first { $0.id == id } ?? all[0]
    }

    /// Human description of a command, for the shortcuts window.
    public static func describe(_ cmd: String) -> String {
        descriptions[cmd] ?? ""
    }

    static let descriptions: [String: String] = [
        "cursor.add-next-match": "Add caret at next occurrence",
        "cursor.skip-match": "Skip occurrence (move last caret to next)",
        "cursor.select-all-matches": "Add carets at all occurrences",
        "cursor.add-above": "Add caret above (column)",
        "cursor.add-below": "Add caret below (column)",
        "cursor.line-ends": "Add carets at ends of selected lines",
        "cursor.split-lines": "Split selection into lines",
        "cursor.undo": "Remove last added caret",
        "line.duplicate": "Duplicate line / selection",
        "line.delete": "Delete line",
        "line.move-up": "Move line up",
        "line.move-down": "Move line down",
        "line.copy-up": "Copy line up",
        "line.copy-down": "Copy line down",
        "line.insert-below": "Insert line below",
        "line.insert-above": "Insert line above",
        "line.open": "Open line (split after caret)",
        "line.join": "Join lines",
        "line.join-previous": "Join with previous line",
        "line.select": "Select line",
        "comment.line": "Toggle line comment",
        "comment.block": "Toggle block comment",
        "edit.indent": "Indent",
        "edit.outdent": "Outdent",
        "edit.cut": "Cut (line if nothing selected)",
        "edit.copy": "Copy (line if nothing selected)",
        "edit.paste": "Paste",
        "edit.undo": "Undo",
        "edit.redo": "Redo",
        "edit.select-all": "Select all",
        "edit.delete-right": "Delete character",
        "edit.delete-word-right": "Delete word forward",
        "edit.delete-word-left": "Delete word backward",
        "edit.kill-line": "Kill to end of line",
        "edit.transpose": "Transpose characters",
        "edit.upcase-word": "Uppercase word",
        "edit.downcase-word": "Lowercase word",
        "edit.upcase": "Uppercase selection",
        "edit.downcase": "Lowercase selection",
        "goto.bracket": "Jump to matching bracket",
        "goto.line": "Go to line",
        "select.expand": "Expand selection",
        "select.shrink": "Shrink selection",
        "move.right": "Forward character",
        "move.left": "Backward character",
        "move.down": "Next line",
        "move.up": "Previous line",
        "move.line-start": "Beginning of line",
        "move.line-end": "End of line",
        "move.word-right": "Forward word",
        "move.word-left": "Backward word",
        "move.page-down": "Page down",
        "move.page-up": "Page up",
        "move.doc-start": "Beginning of buffer",
        "move.doc-end": "End of buffer",
        "view.center": "Recenter on caret",
        "mark.set": "Set mark",
        "mark.cancel": "Cancel (mark, carets, prefix)",
        "mark.exchange": "Exchange caret and mark",
        "win.open-file": "Open file",
        "win.open-folder": "Open folder",
        "win.new-file": "New file",
        "win.save": "Save",
        "win.save-all": "Save all",
        "win.close-tab": "Close tab",
        "win.find": "Find in file",
        "win.replace": "Replace in file",
        "win.find-project": "Find in project",
        "win.format": "Format document",
        "win.goto-definition": "Go to definition",
        "win.toggle-sidebar": "Toggle sidebar",
        "win.toggle-panel": "Toggle bottom panel",
        "win.toggle-preview": "Toggle preview",
        "win.export::pdf": "Export PDF",
        "win.docs": "Typst documentation",
        "win.git": "Git panel",
        "win.zoom-in": "Zoom in",
        "win.zoom-out": "Zoom out",
        "win.toggle-breakpoint": "Toggle breakpoint",
        "win.debug-continue": "Debug: start / continue",
        "win.debug-stop": "Debug: stop",
        "win.debug-next": "Debug: step over",
        "win.debug-in": "Debug: step into",
        "win.debug-out": "Debug: step out",
        "win.next-tab": "Next tab",
        "win.prev-tab": "Previous tab",
        "win.shortcuts": "Keyboard shortcuts",
        "app.preferences": "Preferences",
        "app.quit": "Quit",
        "app.new-window": "New window",
    ]

    /// Chords a key press can match: the key as typed, its unshifted base key
    /// (so `<Shift>slash` matches a typed `?`), and the shifted symbol
    /// without Shift (so `<Ctrl>question` matches too).
    public static func eventChords(typed: String, base: String, mods: KeyMods) -> [Chord] {
        var out = [Chord(typed, mods)]
        if mods.contains(.shift) {
            if base != typed { out.append(Chord(base, mods)) }
            let isLetter = typed.count == 1 && typed.first!.isLetter
            if !isLetter { out.append(Chord(typed, mods.subtracting(.shift))) }
        }
        var seen = Set<Chord>()
        return out.filter { seen.insert($0).inserted }
    }
}
