import Foundation

/// An MCP server the user added: reached at a URL, or started as a command that speaks over its pipes.
struct MCPServer: Codable, Identifiable, Equatable, Sendable {
    enum Transport: String, Codable, Sendable { case http, stdio }

    var id = UUID()
    var name = ""
    var transport = Transport.http
    var url = ""
    /// `Name: value`, one a line.
    var headers = ""
    /// As typed in a terminal; the login shell runs it.
    var command = ""
    /// `NAME=value`, one a line.
    var environment = ""
    var enabled = true

    static func pairs(_ text: String, split: Character) -> [String: String] {
        var pairs: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let at = line.firstIndex(of: split) else { continue }
            let name = line[..<at].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { pairs[name] = line[line.index(after: at)...].trimmingCharacters(in: .whitespaces) }
        }
        return pairs
    }
}

struct MCPTool: Equatable, Sendable {
    let name: String
    let description: String
    /// The JSON schema of the arguments.
    let schema: Data
    /// Whether the server says that the tool changes nothing.
    var readOnly = false
}

struct MCPError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

/// How JSON-RPC messages reach one server and come back.
private protocol MCPTransport: Sendable {
    /// The response to the request `id`; nil for a notification.
    func send(_ message: Data, id: Int?, timeout: Duration) async throws -> Data?
    func close() async
}

/// One initialized session with a server.
actor MCPConnection {
    static let version = "2025-06-18"

    private let transport: any MCPTransport
    private var lastID = 0

    init(_ server: MCPServer, environment: [String: String]) throws {
        switch server.transport {
        case .http:
            guard let url = URL(string: server.url.trimmingCharacters(in: .whitespaces)), url.scheme?.hasPrefix("http") == true
            else { throw MCPError("The URL must start with http:// or https://.") }
            transport = HTTPTransport(url: url, headers: MCPServer.pairs(server.headers, split: ":"))
        case .stdio:
            let command = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { throw MCPError("Enter the command that starts the server.") }
            let added = MCPServer.pairs(server.environment, split: "=")
            transport = try StdioTransport(command: command, environment: environment.merging(added) { $1 })
        }
    }

    /// Initializes the session and returns the server's tools.
    func start() async throws -> [MCPTool] {
        _ = try await request("initialize", [
            "protocolVersion": Self.version, "capabilities": [String: Any](),
            "clientInfo": ["name": "Splash", "version": "1.0"],
        ], timeout: .seconds(60))
        _ = try await transport.send(Self.message(["method": "notifications/initialized"]), id: nil, timeout: .seconds(30))
        var tools: [MCPTool] = []
        var cursor: String?
        repeat {
            let result = try await request("tools/list", cursor.map { ["cursor": $0] } ?? [:], timeout: .seconds(60))
            for tool in result["tools"] as? [[String: Any]] ?? [] {
                guard let name = tool["name"] as? String else { continue }
                let schema = tool["inputSchema"] as? [String: Any] ?? ["type": "object"]
                tools.append(MCPTool(name: name, description: tool["description"] as? String ?? "",
                                     schema: try JSONSerialization.data(withJSONObject: schema, options: .sortedKeys),
                                     readOnly: (tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool ?? false))
            }
            cursor = result["nextCursor"] as? String
        } while cursor != nil && tools.count < 500
        return tools
    }

    /// The text of the tool's result, and whether the tool failed.
    func call(_ name: String, arguments: String) async throws -> (text: String, failed: Bool) {
        let object = arguments.isEmpty ? [:] : try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        guard let object else { throw MCPError("The model sent arguments that are not a JSON object.") }
        let result = try await request("tools/call", ["name": name, "arguments": object], timeout: .seconds(300))
        var parts = (result["content"] as? [[String: Any]] ?? []).map { part in
            part["text"] as? String ?? (part["resource"] as? [String: Any])?["text"] as? String
                ?? "[\(part["type"] as? String ?? "Unknown") content that Splash can’t show]"
        }
        if parts.isEmpty, let structured = result["structuredContent"],
           let data = try? JSONSerialization.data(withJSONObject: structured) {
            parts = [String(decoding: data, as: UTF8.self)]
        }
        return (parts.joined(separator: "\n"), result["isError"] as? Bool ?? false)
    }

    func close() async {
        await transport.close()
    }

    private static func message(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body.merging(["jsonrpc": "2.0"]) { $1 }, options: .withoutEscapingSlashes)
    }

    private func request(_ method: String, _ params: [String: Any], timeout: Duration) async throws -> [String: Any] {
        lastID += 1
        let message = try Self.message(["id": lastID, "method": method, "params": params])
        guard let data = try await transport.send(message, id: lastID, timeout: timeout),
              let response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw MCPError("The server sent no response to \(method).") }
        if let error = response["error"] as? [String: Any] {
            throw MCPError(error["message"] as? String ?? "The server refused \(method).")
        }
        return response["result"] as? [String: Any] ?? [:]
    }
}

/// Whether `data` is the response to the request `id`.
private func answers(_ data: Data, _ id: Int) -> Bool {
    guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any], message["method"] == nil else { return false }
    return message["id"] as? Int == id
}

/// MCP's Streamable HTTP: each message is a POST, answered with JSON or with a stream of events.
private actor HTTPTransport: MCPTransport {
    private let url: URL
    private let headers: [String: String]
    private var session: String?

    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }

    func send(_ message: Data, id: Int?, timeout: Duration) async throws -> Data? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = message
        request.timeoutInterval = Double(timeout.components.seconds)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(MCPConnection.version, forHTTPHeaderField: "MCP-Protocol-Version")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw MCPError("The server did not answer with HTTP.") }
        guard (200..<300).contains(http.statusCode) else {
            throw MCPError("The server answered HTTP \(http.statusCode).")
        }
        session = http.value(forHTTPHeaderField: "Mcp-Session-Id") ?? session
        guard let id else { return nil }
        if http.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true {
            for try await line in bytes.lines where line.hasPrefix("data:") {
                let data = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
                if answers(data, id) { return data }
            }
            return nil
        }
        var data = Data()
        for try await byte in bytes { data.append(byte) }
        return data
    }

    func close() async {
        guard let session else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 2
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        _ = try? await URLSession.shared.data(for: request)
    }
}

/// MCP's stdio: a process that reads and writes one JSON message a line. It ends as its input closes.
private actor StdioTransport: MCPTransport {
    private let process = Process()
    private let input: FileHandle
    private var waiting: [Int: CheckedContinuation<Data, Error>] = [:]
    private var buffer = Data()
    /// The end of what the process wrote to its error output, which says why it stopped.
    private var complaint = ""
    private var ended = false

    init(command: String, environment: [String: String]) throws {
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        // An interactive login shell, so that the PATH holds what the user's terminal has, as npx.
        process.executableURL = URL(filePath: environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-ilc", command]
        process.environment = environment
        process.currentDirectoryURL = URL(filePath: NSHomeDirectory())
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        // A write to a server that has ended fails instead of ending the app.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let output = Self.chunks(stdout.fileHandleForReading)
        let errors = Self.chunks(stderr.fileHandleForReading)
        Task { [weak self] in
            for await chunk in output { await self?.read(chunk) }
            await self?.end()
        }
        Task { [weak self] in
            for await chunk in errors { await self?.complain(chunk) }
        }
    }

    private static func chunks(_ handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { continuation in
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
    }

    func send(_ message: Data, id: Int?, timeout: Duration) async throws -> Data? {
        guard !ended else { throw stopped }
        try input.write(contentsOf: message + Data("\n".utf8))
        guard let id else { return nil }
        let expiry = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await self?.fail(id, MCPError("The server did not answer in time."))
        }
        defer { expiry.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { return continuation.resume(throwing: CancellationError()) }
                if ended { return continuation.resume(throwing: stopped) }
                waiting[id] = continuation
            }
        } onCancel: {
            Task { await self.fail(id, CancellationError()) }
        }
    }

    func close() async {
        try? input.close()
        if process.isRunning { process.terminate() }
        end()
    }

    private var stopped: MCPError {
        let last = complaint.split(whereSeparator: \.isNewline).suffix(3).joined(separator: "\n")
        return MCPError(last.isEmpty ? "The server’s command stopped." : "The server’s command stopped:\n\(last)")
    }

    private func read(_ chunk: Data) {
        buffer.append(chunk)
        while let end = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer.removeSubrange(buffer.startIndex...end)
            receive(line)
        }
    }

    private func receive(_ line: Data) {
        // Lines that are no message, as a shell profile prints, are passed over.
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let method = message["method"] as? String {
            guard let id = message["id"] else { return }
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
            if method == "ping" { reply["result"] = [String: Any]() }
            else { reply["error"] = ["code": -32601, "message": "Method not found"] }
            if let data = try? JSONSerialization.data(withJSONObject: reply) { try? input.write(contentsOf: data + Data("\n".utf8)) }
        } else if let id = message["id"] as? Int {
            waiting.removeValue(forKey: id)?.resume(returning: line)
        }
    }

    private func complain(_ chunk: Data) {
        complaint = String((complaint + String(decoding: chunk, as: UTF8.self)).suffix(2000))
    }

    private func fail(_ id: Int, _ error: Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func end() {
        ended = true
        let error = stopped
        waiting.values.forEach { $0.resume(throwing: error) }
        waiting = [:]
    }
}
