import Foundation

/// Content-Length framed JSON over a child process's stdio.
///
/// LSP and DAP share this framing (`Content-Length: N\r\n\r\n<json>`), so both
/// clients sit on top of `Transport`. Reading happens on background threads;
/// events arrive on the main queue.
public enum RPCEvent {
    case message(JSON)
    case stderr(String)
    case exit(Int32)
}

/// Splits a byte stream into frames: unknown headers are skipped, the length
/// header is matched case-insensitively, bodies that aren't JSON and frames
/// without a length are dropped.
public struct FrameReader {
    private var buffer: [UInt8] = []
    /// Bytes before this index are consumed; the buffer is compacted once per
    /// `feed`, not once per frame.
    private var start = 0
    public init() {}

    public mutating func feed(_ data: [UInt8]) -> [JSON] {
        buffer.append(contentsOf: data)
        var out: [JSON] = []
        while true {
            var pos = start
            var length: Int?
            var headerDone = false
            while let nl = buffer[pos...].firstIndex(of: 10) {
                var line = String(decoding: buffer[pos..<nl], as: UTF8.self)
                pos = nl + 1
                while let last = line.last, last == "\r" || last == " " || last == "\t" { line.removeLast() }
                if line.isEmpty { headerDone = true; break }
                if let colon = line.firstIndex(of: ":"),
                   line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                    length = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                }
            }
            if !headerDone { break }
            guard let n = length, n >= 0 else {
                start = pos
                continue
            }
            guard buffer.count - pos >= n else { break }
            let body = Data(buffer[pos..<pos + n])
            start = pos + n
            if let v = JSON.parse(data: body) {
                out.append(v)
            } else {
                FileHandle.standardError.write("plars: bad message\n".data(using: .utf8)!)
            }
        }
        if start > 0 {
            buffer.removeFirst(start)
            start = 0
        }
        return out
    }

    public static func encode(_ msg: JSON) -> Data {
        let body = msg.serialized()
        let bytes = Array(body.utf8)
        var d = Data("Content-Length: \(bytes.count)\r\n\r\n".utf8)
        d.append(contentsOf: bytes)
        return d
    }
}

/// `@unchecked Sendable`: `inputOpen` and the pipe are only touched on `writer`.
public final class Transport: @unchecked Sendable {
    private let process: Process
    private let stdinPipe = Pipe()
    /// Writes happen here, in order, so a child that stops reading can't
    /// freeze the main thread. `inputOpen` is only touched on this queue.
    private let writer = DispatchQueue(label: "plars-rpc-in")
    private var inputOpen = true
    public var onEvent: ((RPCEvent) -> Void)?

    /// Writing to a child that has exited raises SIGPIPE, whose default
    /// action kills the whole app (and its unsaved work). Ignored, the write
    /// fails with EPIPE instead, which `send` handles.
    private static let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

    public init(argv: [String], cwd: String) throws {
        _ = Transport.ignoreSigpipe
        process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = Env.childEnvironment()
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdout
        process.standardError = stderr
        #if canImport(Darwin)
        // belt and braces: this pipe never raises SIGPIPE, whatever the process does with the signal
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        try process.run()

        let proc = process
        let outThread = Thread { [weak self] in
            var reader = FrameReader()
            let handle = stdout.fileHandleForReading
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                for msg in reader.feed([UInt8](data)) {
                    DispatchQueue.main.async { self?.onEvent?(.message(msg)) }
                }
            }
            proc.waitUntilExit()
            let code = proc.terminationStatus
            DispatchQueue.main.async { self?.onEvent?(.exit(code)) }
        }
        outThread.name = "plars-rpc-out"
        outThread.start()

        let errThread = Thread { [weak self] in
            let handle = stderr.fileHandleForReading
            var pending = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                pending.append(data)
                while let nl = pending.firstIndex(of: 10) {
                    let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...nl)
                    DispatchQueue.main.async { self?.onEvent?(.stderr(line)) }
                }
            }
            if !pending.isEmpty {
                let line = String(decoding: pending, as: UTF8.self)
                DispatchQueue.main.async { self?.onEvent?(.stderr(line)) }
            }
        }
        errThread.name = "plars-rpc-err"
        errThread.start()
    }

    public var processIdentifier: Int32 { process.processIdentifier }
    public var isRunning: Bool { process.isRunning }

    public func send(_ msg: JSON) {
        let data = FrameReader.encode(msg)
        writer.async { [self] in
            guard inputOpen else { return }
            do {
                if #available(macOS 10.15.4, *) {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: data)
                } else {
                    stdinPipe.fileHandleForWriting.write(data)
                }
            } catch {
                // the child is gone: drop this and everything after it
                inputOpen = false
            }
        }
    }

    /// Close the child's stdin once everything sent so far is written.
    public func closeInput() {
        writer.async { [self] in
            guard inputOpen else { return }
            inputOpen = false
            try? stdinPipe.fileHandleForWriting.close()
        }
    }

    /// Wait until everything sent so far has been written (or dropped).
    public func waitForWrites() {
        writer.sync {}
    }

    public func kill() {
        closeInput()
        // a write blocked on a full pipe fails once the child is gone, so the close above can run
        if process.isRunning { process.terminate() }
    }

    /// For quitting, when a delayed `kill` would never run: close the child's
    /// input, give it up to `seconds` to exit on its own, then terminate it.
    /// Blocks the calling thread for at most about that long.
    public func finish(within seconds: Double) {
        closeInput()
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning { process.terminate() }
    }
}

/// The environment for child processes: GUI apps on macOS start with a
/// minimal PATH, so add the usual places tools are installed to.
public enum Env {
    public static let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.cargo/bin", "\(NSHomeDirectory())/.local/bin", "/opt/local/bin"]

    public static var path: String {
        let current = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var parts = current.split(separator: ":").map(String.init)
        for p in extraPaths where !parts.contains(p) { parts.append(p) }
        return parts.joined(separator: ":")
    }

    public static func childEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// The first executable called `name` on the (extended) PATH.
    public static func which(_ name: String) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in path.split(separator: ":") {
            let p = "\(dir)/\(name)"
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue,
               FileManager.default.isExecutableFile(atPath: p) {
                return p
            }
        }
        return nil
    }
}
