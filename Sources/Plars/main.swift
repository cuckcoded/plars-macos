import AppKit
import PlarsKit
import PlarsCore

if CommandLine.arguments.contains("--version") {
    print("Plars \(Plars.version), Typst \(TypstCore.typstVersion)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
