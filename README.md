# Plars for macOS

A native macOS port of [Plars](https://github.com/cuckcoded/plars), the GTK4 /
libadwaita Typst editor, written in Swift with AppKit and WebKit. It keeps the
original's features, settings file and keymaps. Typst itself is compiled
in-process by a small Rust library (`core/`, the `typst` crates behind a C
ABI), so the built-in preview needs nothing installed. Language intelligence,
export, the web preview and the debugger come from
[tinymist](https://github.com/Myriad-Dreamin/tinymist), as in the GTK app.

![Plars with a Typst file open in the editor and the built-in preview beside it](docs/screenshots/editor.png)

## Download

Get the latest version from
[Releases](https://github.com/cuckcoded/plars-macos/releases/latest):
`Plars-<version>-macos-arm64.zip` for Apple silicon,
`Plars-<version>-macos-x86_64.zip` for Intel Macs. It needs macOS 13 or
later and comes with tinymist inside. Unzip it and move `Plars.app` to
*Applications*.

The app is signed ad hoc, not notarized, so macOS refuses to open it the
first time. Either try to open it once and then click *Open Anyway* in
*System Settings → Privacy & Security*, or run:

```sh
xattr -dr com.apple.quarantine /Applications/Plars.app
```

## Screenshots

| | |
|---|---|
| ![The debugger paused at the end of the document, with a breakpoint, the call stack, variables and the debug console](docs/screenshots/debugger.png) | ![The Git panel with the commit graph, staging and branch controls](docs/screenshots/git.png) |
| **Debugger**: breakpoints, call stack, variables, console | **Git**: commit graph, stage, commit, fetch, pull, push |
| ![The Typst Universe browser showing the CeTZ package page](docs/screenshots/universe.png) | ![The Symbols tab beside the editor](docs/screenshots/symbols.png) |
| **Typst Universe**: search packages and templates, read READMEs, download | **Symbols**: every `sym` and `emoji` symbol, one click to insert |

These are taken by the app's smoke test in CI, on the sample project in
`Tests/Fixtures/sample`.

## Build & run

Requirements: macOS 13 or later, Xcode (or the Command Line Tools) with Swift
5.9+, a Rust toolchain (`rustup`), and `tinymist` for the language features
(`brew install tinymist`).

```sh
make app                       # builds dist/Plars.app (Rust core, Swift app, icon)
open dist/Plars.app            # or: make run
make install                   # copies it to /Applications
TINYMIST=$(which tinymist) make app   # puts tinymist inside the app
make test                      # Rust core + Swift unit tests
```

`dist/Plars.app/Contents/MacOS/Plars path/to/project` opens a folder or a
`.typ` file from the terminal; Finder's *Open With* and dropping files on the
Dock icon work too.

The app looks for tinymist at the path set in *Preferences → Typst*, then
`$PLARS_TINYMIST`, then `$PATH` plus `/opt/homebrew/bin`, `/usr/local/bin`,
`~/.cargo/bin` and `~/.local/bin` (an app started from Finder gets no shell
`PATH`), then inside the app bundle. `PLARS_DEBUG=1` mirrors the tinymist log
panel to stderr. Settings use the GTK app's format, in
`~/Library/Application Support/Plars/settings.json`.

CI (`.github/workflows/build.yml`) builds the core, runs the tests, bundles
`Plars.app` and runs the smoke test below on macOS runners, and uploads the
zipped app and the smoke test's screenshots. When a release is published it
does the same on the release's tag and attaches both apps to the release, once
the tag matches the version in `Resources/Info.plist`. Running the workflow
by hand with a release's tag in *release* builds the chosen branch and
attaches its apps to that release.

## Features

| Feature | How |
|---|---|
| Project folder sidebar, tabs | `NSOutlineView` over the folder, refreshed by FSEvents; own tab bar with drag to reorder, close buttons and modified dots |
| Syntax highlighting | an incremental Typst highlighter (markup / code / math modes) in `PlarsKit`, the GTK app's style schemes |
| Live preview, follows the caret, lock to file, detach, partial rendering | tinymist's preview (`tinymist.doStartPreview`, `scrollPreview`, `pinMain`) in a `WKWebView`, or the built-in renderer |
| Built-in bitmap preview | `typst::compile` on a worker queue with the unsaved buffers overlaid; only pages near the screen are rasterized, at zoom × backing scale; click → source and caret → page via `typst-ide`; ⌘-scroll and pinch zoom; dark mode inversion |
| Diagnostics + Problems list | `textDocument/publishDiagnostics`, squiggles in the editor |
| Completion, hover docs, go to definition, format | LSP `completion` with snippets, `hover`, `definition`, `formatting` |
| Outline ("On This Page") | `textDocument/documentSymbol` |
| Export PDF / PNG / SVG / HTML / Markdown | `tinymist.export*` |
| Find / replace in file and in project | find bar with regex, case and whole-word options; project search over the folder |
| Typst Universe browser: search (`author:"Name"` too), sort, categories, disciplines, recent updates, repository; package pages with README, version history, import line; bookmarks | `packages.typst.org/preview/index.json`, cached for a day and for offline use; READMEs rendered with pulldown-cmark in a `WKWebView` with JavaScript off; WebP thumbnails |
| New project from a Universe or local template, local packages and download cache | the Rust core fetches the package into Typst's cache and copies its template, as `typst init` does |
| Typst documentation window and Documentation tab | `WKWebView` on typst.app/docs; the docs' table of contents, searchable, cached for a week |
| Symbols tab | every `sym` and `emoji` symbol, grouped by kind; a click inserts it written for the caret's place (markup, math, code, string) |
| Keymaps: Plars, VS Code, JetBrains, Sublime Text, Emacs, Vim | the GTK app's tables with multi-key sequences; Ctrl becomes ⌘ except in Emacs; Vim normal / insert / visual modes |
| Multiple carets, block selection | add next / all matches, caret above / below, ⌥-click, ⌥-drag block selection, split selection |
| Themes, fonts, minimap, line numbers, current line, wrap, auto-save | *Preferences → Editor* |
| Debugger | `tinymist dap`: breakpoints in the gutter, call stack, lazy variable tree, console evaluate |
| Git panel (⌘⇧G): commit graph of all branches, stage, commit, fetch, pull, push, switch or create branches, create a repository; branch and Fetch in the status bar | the `git` command (porcelain v2 status, `git log --all --topo-order`) |
| Diffs of a changed file or a commit, folding sections, word highlights; changed files coloured in the tree; change bars beside the line numbers | `git show` / an in-process unified diff |

## Layout

```
core/                     Rust: Typst compile / render / jump, symbols, packages, Markdown (C ABI)
Sources/CPlarsCore/       module map for core/include/plars_core.h
Sources/PlarsCore/        Swift wrapper of the core (TypstCore, Renderer)
Sources/PlarsKit/         Foundation-only: settings, keymaps, JSON-RPC, LSP/DAP, editor model,
                          highlighter, Vim, diff, Git, Universe, project search (tested on Linux too)
Sources/Plars/            the AppKit app: window, editor, sidebar, preview, panels, Git, debugger,
                          Universe, preferences, smoke test
Tests/                    unit tests and the fixture project
scripts/                  bundle.sh (Plars.app), smoke.sh (runs the app's smoke test)
```

## Smoke test

`scripts/smoke.sh` launches the bundled app with `--smoke-test` on a copy of
`Tests/Fixtures/sample`. The app drives itself through the features above
(typing, undo, preview, zoom, find, carets, save, tinymist diagnostics,
completion and export, project search, Git commit, debugger, Vim keys, tabs,
detached preview, Universe, preferences, closing with unsaved changes), takes
a screenshot of each step and writes `smoke/report.json`. Steps that need the
network or tinymist are optional; the others fail the run. If the app crashes,
the script prints the crash report and an lldb backtrace. CI runs it on Apple
silicon and Intel macOS runners and keeps the screenshots as an artifact.
