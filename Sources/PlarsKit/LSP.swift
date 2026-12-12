import Foundation

public enum LSPEvent {
    case diagnostics(uri: String, diagnostics: [JSON])
    case notification(method: String, params: JSON)
    case showDocument(JSON)
    case log(String)
    case ready
    case exit(Int32)
}

/// Minimal LSP client for `tinymist lsp`. Callbacks and events arrive on the main queue.
public final class LSPClient {
    public typealias Callback = (Result<JSON, LSPError>) -> Void

    public struct LSPError: Error, CustomStringConvertible {
        public let value: JSON
        public var message: String { value["message"].string ?? value.serialized() }
        public var description: String { message }
    }

    public static func tinymistConfig() -> JSON {
        [
            "exportPdf": "never",
            "compileStatus": "enable",
            "formatterMode": "typstyle",
            "semanticTokens": "disable",
            "systemFonts": true,
            "preview": ["background": ["enabled": false]],
        ]
    }

    private enum Queued {
        case request(String, JSON, Callback?)
        case notify(String, JSON)
    }

    private let transport: Transport
    private var nextID = 1
    private var pending: [Int: Callback] = [:]
    private var queue: [Queued] = []
    public private(set) var ready = false
    private let handler: (LSPEvent) -> Void

    public init(tinymist: String, root: String, handler: @escaping (LSPEvent) -> Void) throws {
        transport = try Transport(argv: [tinymist, "lsp"], cwd: root)
        self.handler = handler
        transport.onEvent = { [weak self] ev in self?.onEvent(ev) }

        let rootURI = Paths.uri(root)
        let name = (root as NSString).lastPathComponent
        let params: JSON = [
            "processId": JSON(Int(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": ["name": "plars"],
            "rootUri": JSON(rootURI),
            "workspaceFolders": [["uri": JSON(rootURI), "name": JSON(name)]],
            "initializationOptions": LSPClient.tinymistConfig(),
            "capabilities": [
                "general": ["positionEncodings": ["utf-16"]],
                "window": ["showDocument": ["support": true]],
                "workspace": ["configuration": true, "workspaceFolders": true],
                "textDocument": [
                    "synchronization": ["didSave": true],
                    "publishDiagnostics": ["relatedInformation": true],
                    "completion": ["completionItem": [
                        "snippetSupport": true,
                        "documentationFormat": ["markdown", "plaintext"],
                    ]],
                    "hover": ["contentFormat": ["markdown", "plaintext"]],
                    "documentSymbol": ["hierarchicalDocumentSymbolSupport": true],
                    "definition": ["linkSupport": true],
                    "formatting": [:],
                ],
            ],
        ]
        rawRequest("initialize", params) { [weak self] res in
            guard let self else { return }
            if case let .failure(e) = res {
                self.handler(.log("[plars] initialize failed: \(e.message)"))
                return
            }
            self.rawNotify("initialized", [:])
            self.rawNotify("workspace/didChangeConfiguration", ["settings": LSPClient.tinymistConfig()])
            self.ready = true
            let queued = self.queue
            self.queue.removeAll()
            for q in queued {
                switch q {
                case let .request(m, p, cb): self.rawRequest(m, p, cb)
                case let .notify(m, p): self.rawNotify(m, p)
                }
            }
            self.handler(.ready)
        }
    }

    public var processIdentifier: Int32 { transport.processIdentifier }

    public func stop() {
        if ready {
            rawRequest("shutdown", .null, nil)
            rawNotify("exit", .null)
        }
        ready = false
        let t = transport
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { t.kill() }
    }

    // MARK: public API

    public func request(_ method: String, _ params: JSON, _ cb: @escaping Callback) {
        if ready { rawRequest(method, params, cb) } else { queue.append(.request(method, params, cb)) }
    }

    public func notify(_ method: String, _ params: JSON) {
        if ready { rawNotify(method, params) } else { queue.append(.notify(method, params)) }
    }

    public func command(_ name: String, _ args: JSON, _ cb: @escaping Callback) {
        request("workspace/executeCommand", ["command": JSON(name), "arguments": args], cb)
    }

    public func didOpen(path: String, text: String, version: Int) {
        notify("textDocument/didOpen", ["textDocument": [
            "uri": JSON(Paths.uri(path)), "languageId": "typst", "version": JSON(version), "text": JSON(text),
        ]])
    }

    /// A change without `range` replaces the whole document — valid even though
    /// tinymist advertises incremental sync.
    public func didChange(path: String, text: String, version: Int) {
        notify("textDocument/didChange", [
            "textDocument": ["uri": JSON(Paths.uri(path)), "version": JSON(version)],
            "contentChanges": [["text": JSON(text)]],
        ])
    }

    public func didSave(path: String) {
        notify("textDocument/didSave", ["textDocument": ["uri": JSON(Paths.uri(path))]])
    }

    public func didClose(path: String) {
        notify("textDocument/didClose", ["textDocument": ["uri": JSON(Paths.uri(path))]])
    }

    // MARK: plumbing

    private func rawRequest(_ method: String, _ params: JSON, _ cb: Callback?) {
        let id = nextID
        nextID += 1
        if let cb { pending[id] = cb }
        var msg: JSON = ["jsonrpc": "2.0", "id": JSON(id), "method": JSON(method)]
        if !params.isNull { msg["params"] = params }
        transport.send(msg)
    }

    private func rawNotify(_ method: String, _ params: JSON) {
        var msg: JSON = ["jsonrpc": "2.0", "method": JSON(method)]
        if !params.isNull { msg["params"] = params }
        transport.send(msg)
    }

    private func reply(_ id: JSON, _ result: JSON) {
        transport.send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func onEvent(_ ev: RPCEvent) {
        switch ev {
        case let .message(msg): onMessage(msg)
        case let .stderr(line): handler(.log(line))
        case let .exit(code):
            ready = false
            let callbacks = pending.values
            pending.removeAll()
            for cb in callbacks { cb(.failure(LSPError(value: ["message": "language server exited"]))) }
            handler(.exit(code))
        }
    }

    /// Handles one message from the server (internal so tests can feed it).
    func onMessage(_ msg: JSON) {
        let params = msg["params"]
        guard let method = msg["method"].string else {
            guard let id = msg["id"].int, let cb = pending.removeValue(forKey: id) else { return }
            let err = msg["error"]
            if !err.isNull { cb(.failure(LSPError(value: err))) } else { cb(.success(msg["result"])) }
            return
        }
        let id = msg["id"]
        if !id.isNull {
            switch method {
            case "workspace/configuration":
                let n = params["items"].arr.count
                reply(id, .array(Array(repeating: LSPClient.tinymistConfig(), count: n)))
            case "window/showDocument":
                reply(id, ["success": true])
                handler(.showDocument(params))
            default:
                reply(id, .null)
            }
            return
        }
        switch method {
        case "textDocument/publishDiagnostics":
            handler(.diagnostics(uri: params["uri"].str, diagnostics: params["diagnostics"].arr))
        case "window/logMessage", "window/showMessage":
            handler(.log(params["message"].str))
        default:
            handler(.notification(method: method, params: params))
        }
    }
}

public enum DAPEvent {
    case event(String, JSON)
    case log(String)
    case exit
}

/// Minimal Debug Adapter Protocol client for `tinymist dap`.
public final class DAPClient {
    /// (success, body, message)
    public typealias Callback = (Bool, JSON, String) -> Void

    private let transport: Transport
    private var seq = 0
    private var pending: [Int: Callback] = [:]
    public private(set) var alive = true
    private let handler: (DAPEvent) -> Void

    public init(tinymist: String, cwd: String, handler: @escaping (DAPEvent) -> Void) throws {
        transport = try Transport(argv: [tinymist, "dap"], cwd: cwd)
        self.handler = handler
        transport.onEvent = { [weak self] ev in self?.onEvent(ev) }
    }

    public func kill() { transport.kill() }

    /// tinymist rejects `{}` for argument-less requests (configurationDone,
    /// threads), so `.null` omits the `arguments` field entirely.
    public func request(_ command: String, _ args: JSON, _ cb: @escaping Callback) {
        seq += 1
        var msg: JSON = ["seq": JSON(seq), "type": "request", "command": JSON(command)]
        if !args.isNull { msg["arguments"] = args }
        pending[seq] = cb
        transport.send(msg)
    }

    private func onEvent(_ ev: RPCEvent) {
        switch ev {
        case let .message(msg):
            switch msg["type"].string {
            case "response":
                let rs = msg["request_seq"].int ?? 0
                if let cb = pending.removeValue(forKey: rs) {
                    cb(msg["success"].bool ?? false, msg["body"], msg["message"].str)
                }
            case "event":
                handler(.event(msg["event"].str, msg["body"]))
            case "request":
                // reverse requests (runInTerminal, ...) are not supported
                seq += 1
                transport.send(["seq": JSON(seq), "type": "response", "request_seq": msg["seq"],
                                "command": msg["command"], "success": false, "message": "not supported"])
            default: break
            }
        case let .stderr(line): handler(.log(line))
        case .exit:
            alive = false
            let callbacks = pending.values
            pending.removeAll()
            for cb in callbacks { cb(false, .null, "debug adapter exited") }
            handler(.exit)
        }
    }
}
