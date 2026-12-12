import Foundation

/// A single tool exposed by an MCP server, in a form Veil can hand to the model.
struct MCPToolDef {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    let serverName: String

    /// OpenAI function-tool schema: {type:"function", function:{name, description, parameters}}
    var openAIFunction: [String: Any] {
        ["type": "function",
         "function": ["name": name, "description": description, "parameters": inputSchema]]
    }
}

enum MCPError: LocalizedError {
    case launchFailed(String)
    case protocolError(String)
    case timeout
    case toolError(String)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let m): return "MCP server failed to start: \(m)"
        case .protocolError(let m): return "MCP protocol error: \(m)"
        case .timeout: return "MCP server timed out"
        case .toolError(let m): return "MCP tool error: \(m)"
        }
    }
}

/// One running MCP server subprocess. Speaks newline-delimited JSON-RPC 2.0 over stdio.
final class MCPServerConnection {
    let config: MCPServerConfig
    private var process: Process?
    private var stdinHandle: FileHandle?
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private var readBuffer = Data()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private let lock = NSLock()
    private(set) var tools: [MCPToolDef] = []

    init(config: MCPServerConfig) { self.config = config }

    // MARK: - Lifecycle

    func start() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolveCommand(config.command))
        process.arguments = config.args
        var env = ProcessInfo.processInfo.environment
        for (k, v) in config.env { env[k] = v }
        process.environment = env
        process.standardInput = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do { try process.run() } catch {
            DebugLog.write("MCP '\(config.name)': run FAILED for \(process.executableURL?.path ?? "?"): \(error.localizedDescription)")
            throw MCPError.launchFailed("\(config.command): \(error.localizedDescription)")
        }
        DebugLog.write("MCP '\(config.name)': process running at \(process.executableURL?.path ?? "?")")
        self.process = process
        if let inPipe = process.standardInput as? Pipe { stdinHandle = inPipe.fileHandleForWriting }

        startReading()
        _ = try? await handshake()
    }

    private func resolveCommand(_ command: String) -> String {
        if command.hasPrefix("/") || command.hasPrefix("./") { return command }
        // Resolve a bare command name against PATH plus common install locations.
        // (Apps launched via `open` may have a minimal launchd PATH.)
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        for dir in dirs where !seen.contains(dir) {
            seen.insert(dir)
            let candidate = "\(dir)/\(command)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return command
    }

    private func startReading() {
        let handle = stdoutPipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] fh in
            guard let self else { return }
            let data = fh.availableData
            guard !data.isEmpty else { return }
            // Collect complete lines under the lock, then process them OUTSIDE the lock.
            // (NSLock is not reentrant, so handleMessage must not re-acquire it.)
            var lines: [String] = []
            self.lock.lock()
            self.readBuffer.append(data)
            while let nl = self.readBuffer.firstIndex(of: 0x0A) {
                let lineData = self.readBuffer.subdata(in: self.readBuffer.startIndex..<nl)
                self.readBuffer.removeSubrange(self.readBuffer.startIndex...nl)
                if let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                    lines.append(line)
                }
            }
            self.lock.unlock()
            for line in lines { self.handleMessage(line) }
        }
    }

    private func handleMessage(_ line: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            DebugLog.write("MCP '\(config.name)': JSON parse failed for line prefix: \(line.prefix(80))")
            return
        }
        lock.lock()
        let id = obj["id"] as? Int
        let cont = id.flatMap { pending[$0] }
        if let id { pending.removeValue(forKey: id) }
        lock.unlock()
        guard let cont else { return } // notification — nothing waiting on it
        if let err = obj["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "unknown error"
            cont.resume(throwing: MCPError.protocolError(msg))
        } else {
            cont.resume(returning: (obj["result"] as? [String: Any]) ?? [:])
        }
    }

    private func send(_ obj: [String: Any]) throws {
        guard let handle = stdinHandle else { throw MCPError.protocolError("stdin not available") }
        guard let json = try? JSONSerialization.data(withJSONObject: obj),
              var s = String(data: json, encoding: .utf8) else { return }
        s += "\n"
        handle.write(s.data(using: .utf8)!)
    }

    private func request(method: String, params: [String: Any]?, timeout: Double = 30) async throws -> [String: Any] {
        lock.lock(); let id = nextId; nextId += 1; lock.unlock()
        var obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { obj["params"] = params }

        return try await withThrowingTaskGroup(of: [String: Any].self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                    self.lock.lock(); self.pending[id] = cont; self.lock.unlock()
                    do { try self.send(obj) } catch { cont.resume(throwing: error) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw MCPError.timeout
            }
            defer { group.cancelAll() }
            let result = try await group.next()!
            // If the real request lost the race, drop its dangling continuation.
            self.lock.lock(); let stale = self.pending.removeValue(forKey: id); self.lock.unlock()
            stale?.resume(throwing: MCPError.timeout)
            return result
        }
    }

    private func notify(method: String, params: [String: Any]?) {
        var obj: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { obj["params"] = params }
        try? send(obj)
    }

    // MARK: - MCP handshake + tool operations

    private func handshake() async throws {
        let initParams: [String: Any] = [
            "protocolVersion": "2025-06-18",
            "capabilities": [:],
            "clientInfo": ["name": "veil", "version": "1.0"]
        ]
        _ = try await request(method: "initialize", params: initParams, timeout: 20)
        notify(method: "notifications/initialized", params: nil)
        let list = try await request(method: "tools/list", params: [:], timeout: 20)
        parseTools(list)
    }

    private func parseTools(_ result: [String: Any]) {
        guard let rawTools = result["tools"] as? [[String: Any]] else { return }
        var parsed: [MCPToolDef] = []
        for t in rawTools {
            guard let name = t["name"] as? String else { continue }
            let desc = (t["description"] as? String) ?? ""
            let schema = (t["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
            parsed.append(MCPToolDef(name: name, description: desc, inputSchema: schema, serverName: config.name))
        }
        tools = parsed
    }

    func refreshTools() async throws {
        let list = try await request(method: "tools/list", params: [:], timeout: 20)
        parseTools(list)
    }

    /// Call a tool and return its textual result.
    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        let params: [String: Any] = ["name": name, "arguments": arguments]
        let result = try await request(method: "tools/call", params: params, timeout: 120)
        if let isError = result["isError"] as? Bool, isError {
            let text = extractText(result)
            throw MCPError.toolError(text.isEmpty ? "tool reported an error" : text)
        }
        return extractText(result)
    }

    private func extractText(_ result: [String: Any]) -> String {
        guard let content = result["content"] as? [[String: Any]] else { return "" }
        var out = ""
        for part in content {
            if let t = part["text"] as? String { out += t }
        }
        return out
    }

    func stop() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        process?.terminate()
        process = nil
        stdinHandle = nil
    }
}

/// Aggregates all configured MCP servers and their tools.
final class MCPManager {
    private var connections: [UUID: MCPServerConnection] = [:]
    private(set) var allTools: [MCPToolDef] = []

    /// (Re)start the given servers and collect their tools.
    func load(servers: [MCPServerConfig]) async {
        DebugLog.write("MCP load: \(servers.count) servers configured")
        stopAll()
        for server in servers where server.enabled {
            let conn = MCPServerConnection(config: server)
            do {
                try await conn.start()
                connections[server.id] = conn
                DebugLog.write("MCP started '\(server.name)' with \(conn.tools.count) tools")
            } catch {
                DebugLog.write("MCP failed '\(server.name)': \(error.localizedDescription)")
            }
        }
        rebuildToolIndex()
    }

    private func rebuildToolIndex() {
        var tools: [MCPToolDef] = []
        for conn in connections.values { tools.append(contentsOf: conn.tools) }
        allTools = tools
        DebugLog.write("MCP tool index: \(tools.map { $0.name }.joined(separator: ", "))")
    }

    func connection(for tool: MCPToolDef) -> MCPServerConnection? {
        connections.values.first { $0.config.name == tool.serverName }
    }

    func openAITools() -> [[String: Any]] {
        allTools.map { $0.openAIFunction }
    }

    func callTool(_ tool: MCPToolDef, arguments: [String: Any]) async throws -> String {
        guard let conn = connection(for: tool) else { throw MCPError.protocolError("server for \(tool.name) not running") }
        return try await conn.callTool(name: tool.name, arguments: arguments)
    }

    func stopAll() {
        for conn in connections.values { conn.stop() }
        connections = [:]
        allTools = []
    }
}