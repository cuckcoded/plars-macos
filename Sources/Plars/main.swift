import AppKit
import PlarsKit
import PlarsCore

// a line at a time, so a log written to a file is complete up to a crash
setvbuf(stdout, nil, _IOLBF, 0)
// a write to a child process (tinymist, git) that has exited fails with
// EPIPE instead of killing the app
signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--version") {
    print("Plars \(Plars.version), Typst \(TypstCore.typstVersion)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
