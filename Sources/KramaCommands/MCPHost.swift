import Foundation
import KramaCore
import os

/// Persisted configuration for one external MCP server hosted by Krama (`KRAMA_SPEC.md` §9.4, Phase 10 item 2).
public struct MCPServerConfig: Sendable, Codable, Equatable {
    public enum Transport: Sendable, Codable, Equatable {
        case stdio(command: String, args: [String], env: [String: String], cwd: String?)
        case http(url: String, headers: [String: String])
    }

    public var name: String
    public var transport: Transport
    public var enabled: Bool
    public var source: String   // "manual", "registry", "imported:<client>"
    public var installedDir: String?

    public init(
        name: String,
        transport: Transport,
        enabled: Bool = true,
        source: String = "manual",
        installedDir: String? = nil
    ) {
        self.name = name
        self.transport = transport
        self.enabled = enabled
        self.source = source
        self.installedDir = installedDir
    }
}

/// Live client session to an external MCP server over either **stdio** (child process)
/// or **Streamable HTTP** (`POST` JSON-RPC 2.0).
public final class MCPHostClient: @unchecked Sendable {
    public let config: MCPServerConfig
    private let runtimes: HermeticRuntimeManager
    private let lock = OSAllocatedUnfairLock()
    /// Serializes concurrent RPC calls to this server so overlapping agent calls never race on the stdio pipe/readBuffer.
    private let rpcLock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var readBuffer = Data()
    private var nextID: Int = 1
    public private(set) var isConnected: Bool = false
    public private(set) var serverInfo: [String: String] = [:]
    public private(set) var lastError: String?

    public init(config: MCPServerConfig, runtimes: HermeticRuntimeManager = HermeticRuntimeManager()) {
        self.config = config
        self.runtimes = runtimes
    }

    deinit {
        disconnect()
    }

    public func connect(timeout: TimeInterval = 10.0) throws {
        disconnect()
        switch config.transport {
        case .stdio(let command, let args, let env, let cwd):
            let proc = Process()
            let resolved = runtimes.resolveExecutable(command)
            if resolved.contains("/") {
                proc.executableURL = URL(fileURLWithPath: resolved)
                proc.arguments = args
            } else {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = [resolved] + args
            }
            proc.environment = runtimes.environment(merging: env)
            if let cwd, !cwd.isEmpty {
                proc.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
            }
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            // Discard child stderr to /dev/null so chatty servers never block on an unread 64 KB pipe buffer.
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                lastError = "failed to launch '\(command)': \(error.localizedDescription)"
                throw CommandError(lastError!)
            }
            lock.withLock {
                self.process = proc
                self.stdinPipe = inPipe
                self.stdoutPipe = outPipe
                self.readBuffer = Data()
            }

            // MCP initialize handshake
            let initResult = try sendRPC(
                method: "initialize",
                params: [
                    "protocolVersion": .string(MCPServer.versions[0]),
                    "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("Krama"), "version": .string("0.1")]),
                ],
                timeout: timeout
            )
            if case .object(let obj) = initResult, case .object(let info)? = obj["serverInfo"] {
                var map: [String: String] = [:]
                for (k, v) in info {
                    if let s = v.stringValue { map[k] = s }
                }
                serverInfo = map
            }
            // Send notifications/initialized (no id)
            try sendNotification(method: "notifications/initialized", params: [:])
            isConnected = true
            lastError = nil

        case .http:
            let initResult = try sendRPC(
                method: "initialize",
                params: [
                    "protocolVersion": .string(MCPServer.versions[0]),
                    "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("Krama"), "version": .string("0.1")]),
                ],
                timeout: timeout
            )
            if case .object(let obj) = initResult, case .object(let info)? = obj["serverInfo"] {
                var map: [String: String] = [:]
                for (k, v) in info {
                    if let s = v.stringValue { map[k] = s }
                }
                serverInfo = map
            }
            isConnected = true
            lastError = nil
        }
    }

    public func disconnect() {
        let proc: Process? = lock.withLock {
            let p = self.process
            self.process = nil
            self.stdinPipe = nil
            self.stdoutPipe = nil
            self.readBuffer = Data()
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        isConnected = false
    }

    public func listTools(timeout: TimeInterval = 10.0) throws -> JSONValue {
        try sendRPC(method: "tools/list", params: [:], timeout: timeout)
    }

    public func callTool(name: String, arguments: [String: JSONValue], timeout: TimeInterval = 30.0) throws -> JSONValue {
        try sendRPC(
            method: "tools/call",
            params: [
                "name": .string(name),
                "arguments": .object(arguments),
            ],
            timeout: timeout
        )
    }

    private func nextRequestID() -> Int {
        lock.withLock {
            let id = nextID
            nextID += 1
            return id
        }
    }

    private func sendNotification(method: String, params: [String: JSONValue]) throws {
        guard case .stdio = config.transport else { return }
        rpcLock.lock()
        defer { rpcLock.unlock() }
        let payload: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
            "params": .object(params),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(payload)
        line.append(0x0A)
        guard let inHandle = lock.withLock({ stdinPipe?.fileHandleForWriting }) else {
            throw CommandError("MCP stdio server '\(config.name)' is not running")
        }
        try inHandle.write(contentsOf: line)
    }

    private func sendRPC(method: String, params: [String: JSONValue], timeout: TimeInterval) throws -> JSONValue {
        rpcLock.lock()
        defer { rpcLock.unlock() }
        let reqID = nextRequestID()
        let payload: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(reqID)),
            "method": .string(method),
            "params": .object(params),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bodyData = try encoder.encode(payload)

        switch config.transport {
        case .stdio:
            var line = bodyData
            line.append(0x0A)
            guard let (inHandle, outHandle) = lock.withLock({
                if let i = stdinPipe?.fileHandleForWriting, let o = stdoutPipe?.fileHandleForReading { return (i, o) }
                return nil
            }) else {
                throw CommandError("MCP stdio server '\(config.name)' is not connected")
            }
            try inHandle.write(contentsOf: line)
            return try readStdioResponse(matchingID: reqID, handle: outHandle, timeout: timeout)

        case .http(let urlString, let headers):
            guard let url = URL(string: urlString) else {
                throw CommandError("MCP HTTP server '\(config.name)' has invalid URL '\(urlString)'")
            }
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

            let result: SyncHTTP.Result
            do {
                result = try SyncHTTP.send(req, timeout: timeout)
            } catch {
                throw CommandError("MCP HTTP '\(method)' to '\(config.name)': \(error.localizedDescription)")
            }
            if let httpResp = result.response, !(200...299).contains(httpResp.statusCode) {
                let text = String(decoding: result.data, as: UTF8.self)
                throw CommandError("MCP HTTP \(httpResp.statusCode) from '\(config.name)': \(text)")
            }
            guard !result.data.isEmpty else {
                throw CommandError("MCP HTTP server '\(config.name)' returned empty body")
            }
            let jsonData = extractJSONFromPossibleSSE(result.data)
            return try decodeRPCResult(from: jsonData)
        }
    }

    private func extractJSONFromPossibleSSE(_ data: Data) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            return data
        }
        // SSE format: pick the last `data: {...}` line
        var lastPayload: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("data:") {
                let payload = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
                if payload.hasPrefix("{") { lastPayload = payload }
            }
        }
        return lastPayload.map { Data($0.utf8) } ?? data
    }

    private func readStdioResponse(matchingID reqID: Int, handle: FileHandle, timeout: TimeInterval) throws -> JSONValue {
        let fd = handle.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            // Check buffered lines first
            if let line = popNextLine() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                if let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8)),
                   case .object(let obj) = parsed,
                   let idNum = obj["id"]?.numberValue,
                   Int(exactly: idNum) == reqID {
                    return try unwrapRPCObject(obj)
                }
                continue
            }

            let remainingMs = max(10, Int32(min(250, deadline.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    let slice = Array(chunk[0..<n])
                    lock.withLock { readBuffer.append(contentsOf: slice) }
                } else {
                    break // EOF
                }
            } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                break
            }
        }
        throw CommandError("MCP stdio server '\(config.name)' timed out waiting for response \(reqID)")
    }

    private func popNextLine() -> String? {
        lock.withLock {
            guard let nl = readBuffer.firstIndex(of: 0x0A) else { return nil }
            let lineData = readBuffer[readBuffer.startIndex..<nl]
            readBuffer.removeSubrange(readBuffer.startIndex...nl)
            return String(decoding: lineData, as: UTF8.self)
        }
    }

    private func decodeRPCResult(from data: Data) throws -> JSONValue {
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .object(let obj) = decoded else {
            throw CommandError("MCP server '\(config.name)' returned non-object JSON-RPC response")
        }
        return try unwrapRPCObject(obj)
    }

    private func unwrapRPCObject(_ obj: [String: JSONValue]) throws -> JSONValue {
        if case .object(let err)? = obj["error"] {
            let msg = err["message"]?.stringValue ?? "MCP error"
            let code = err["code"]?.numberValue.flatMap(Int.init(exactly:)) ?? CommandError.failed
            throw CommandError(msg, code: code)
        }
        return obj["result"] ?? .null
    }
}

// MARK: - Official MCP Registry Search & Install

public struct MCPRegistryEntry: Sendable, Codable, Equatable {
    public var name: String
    public var description: String
    public var version: String?
    public var registryType: String?   // "npm", "pypi", "remote"
    public var packageIdentifier: String?
    public var remoteURL: String?
}

public enum MCPRegistryClient {
    public static let baseURL = "https://registry.modelcontextprotocol.io/v0/servers"

    /// Parses the official MCP registry JSON payload into `MCPRegistryEntry` records (pure & unit-testable).
    public static func parseRegistryResponse(_ data: Data) -> [MCPRegistryEntry] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
        let items: [JSONValue]
        if case .object(let obj) = root, case .array(let arr)? = obj["servers"] {
            items = arr
        } else if case .array(let arr) = root {
            items = arr
        } else {
            return []
        }

        var entries: [MCPRegistryEntry] = []
        for item in items {
            guard case .object(let raw) = item else { continue }
            let srv: [String: JSONValue]
            if case .object(let nested)? = raw["server"] {
                srv = nested
            } else {
                srv = raw
            }
            guard let name = srv["name"]?.stringValue, !name.isEmpty else { continue }
            let desc = srv["description"]?.stringValue ?? ""
            let ver = srv["version"]?.stringValue
            var regType: String?
            var pkgID: String?
            var remoteURL: String?

            if case .array(let pkgs)? = srv["packages"], case .object(let firstPkg)? = pkgs.first {
                regType = firstPkg["registryType"]?.stringValue ?? firstPkg["registry_name"]?.stringValue
                pkgID = firstPkg["identifier"]?.stringValue ?? firstPkg["name"]?.stringValue
            }
            if case .array(let remotes)? = srv["remotes"], case .object(let firstRemote)? = remotes.first {
                remoteURL = firstRemote["url"]?.stringValue
                if regType == nil { regType = "remote" }
            }
            entries.append(MCPRegistryEntry(
                name: name,
                description: desc,
                version: ver,
                registryType: regType,
                packageIdentifier: pkgID,
                remoteURL: remoteURL
            ))
        }
        return entries
    }

    /// Searches `registry.modelcontextprotocol.io` using the shared `SyncHTTP` helper.
    public static func search(query: String, limit: Int = 20, timeout: TimeInterval = 8.0) throws -> [MCPRegistryEntry] {
        var comps = URLComponents(string: baseURL)!
        var q: [URLQueryItem] = [URLQueryItem(name: "limit", value: String(limit))]
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            q.append(URLQueryItem(name: "search", value: query))
        }
        comps.queryItems = q
        guard let url = comps.url else { throw CommandError("invalid MCP registry query") }

        let data: Data
        do {
            data = try SyncHTTP.get(url: url, accept: "application/json", timeout: timeout)
        } catch {
            throw CommandError("MCP registry error: \(error.localizedDescription)")
        }
        return parseRegistryResponse(data)
    }

    /// Converts a registry entry into an isolated `MCPServerConfig` using Krama's hermetic `uvx`/`bunx` or HTTP.
    public static func makeServerConfig(from entry: MCPRegistryEntry, alias: String? = nil, installRoot: URL) -> MCPServerConfig {
        let shortName = SchemaCompiler.sanitizeToken(alias ?? entry.name.split(separator: "/").last.map(String.init) ?? entry.name)
        let isolatedDir = installRoot.appendingPathComponent(shortName, isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedDir, withIntermediateDirectories: true)

        if let remoteURL = entry.remoteURL, !remoteURL.isEmpty {
            return MCPServerConfig(
                name: shortName,
                transport: .http(url: remoteURL, headers: [:]),
                enabled: true,
                source: "registry:\(entry.name)",
                installedDir: isolatedDir.path
            )
        }
        let pkg = entry.packageIdentifier ?? entry.name
        switch (entry.registryType ?? "npm").lowercased() {
        case "pypi", "python", "uv":
            return MCPServerConfig(
                name: shortName,
                transport: .stdio(command: "uvx", args: [pkg], env: [:], cwd: isolatedDir.path),
                enabled: true,
                source: "registry:\(entry.name)",
                installedDir: isolatedDir.path
            )
        default:
            return MCPServerConfig(
                name: shortName,
                transport: .stdio(command: "bunx", args: ["-y", pkg], env: [:], cwd: isolatedDir.path),
                enabled: true,
                source: "registry:\(entry.name)",
                installedDir: isolatedDir.path
            )
        }
    }
}

// MARK: - External Config Import & Diff-Previewed Export (`krm mcp import` / `krm mcp export`)

public enum MCPConfigMigrator {
    public struct ClientLocation: Sendable {
        public var clientName: String
        public var url: URL
        public init(clientName: String, url: URL) { self.clientName = clientName; self.url = url }
    }

    public static func defaultLocations(projectDir: String? = nil) -> [ClientLocation] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        var locs: [ClientLocation] = [
            ClientLocation(clientName: "claude", url: home.appendingPathComponent(".claude.json")),
            ClientLocation(clientName: "claude-desktop", url: home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")),
            ClientLocation(clientName: "gemini", url: home.appendingPathComponent(".gemini/settings.json")),
        ]
        if let projectDir, !projectDir.isEmpty {
            locs.append(ClientLocation(clientName: "project", url: URL(fileURLWithPath: projectDir, isDirectory: true).appendingPathComponent(".mcp.json")))
        }
        return locs
    }

    /// Read-only import from Claude Code, Claude Desktop, Gemini CLI, and `.mcp.json` (`KRAMA_SPEC.md` §9.4).
    public static func importServers(from locations: [ClientLocation]) -> [MCPServerConfig] {
        var imported: [MCPServerConfig] = []
        var seen: Set<String> = []
        for loc in locations {
            guard let data = try? Data(contentsOf: loc.url),
                  let root = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .object(let obj) = root,
                  case .object(let servers)? = obj["mcpServers"] else { continue }

            for name in servers.keys.sorted() {
                let cleanName = SchemaCompiler.sanitizeToken(name)
                if cleanName == "krama" || seen.contains(cleanName) { continue }
                guard case .object(let cfg)? = servers[name] else { continue }

                if let url = cfg["url"]?.stringValue ?? cfg["httpUrl"]?.stringValue, !url.isEmpty {
                    var headers: [String: String] = [:]
                    if case .object(let h)? = cfg["headers"] {
                        for (hk, hv) in h { if let s = hv.stringValue { headers[hk] = s } }
                    }
                    imported.append(MCPServerConfig(
                        name: cleanName,
                        transport: .http(url: url, headers: headers),
                        enabled: true,
                        source: "imported:\(loc.clientName)"
                    ))
                    seen.insert(cleanName)
                } else if let cmd = cfg["command"]?.stringValue, !cmd.isEmpty {
                    var args: [String] = []
                    if case .array(let arr)? = cfg["args"] {
                        args = arr.compactMap(\.stringValue)
                    }
                    var env: [String: String] = [:]
                    if case .object(let e)? = cfg["env"] {
                        for (ek, ev) in e { if let s = ev.stringValue { env[ek] = s } }
                    }
                    let cwd = cfg["cwd"]?.stringValue
                    imported.append(MCPServerConfig(
                        name: cleanName,
                        transport: .stdio(command: cmd, args: args, env: env, cwd: cwd),
                        enabled: true,
                        source: "imported:\(loc.clientName)"
                    ))
                    seen.insert(cleanName)
                }
            }
        }
        return imported
    }

    public struct ExportPlan: Sendable, Equatable {
        public var clientName: String
        public var targetPath: String
        public var diff: String
        public var proposedContent: String
        public var applied: Bool
    }

    /// Computes a unified diff exporting `servers` to another client's config file, and only writes
    /// when `confirm == true` (`KRAMA_SPEC.md` §9.4 S7).
    public static func exportServers(
        _ servers: [MCPServerConfig],
        to location: ClientLocation,
        confirm: Bool
    ) throws -> ExportPlan {
        let existingText = (try? String(contentsOf: location.url, encoding: .utf8)) ?? "{}\n"
        var rootObj: [String: JSONValue] = [:]
        if let data = existingText.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
           case .object(let obj) = decoded {
            rootObj = obj
        }
        var mcpMap: [String: JSONValue] = [:]
        if case .object(let existing)? = rootObj["mcpServers"] {
            mcpMap = existing
        }

        for s in servers where s.enabled {
            switch s.transport {
            case .stdio(let command, let args, let env, let cwd):
                var entry: [String: JSONValue] = [
                    "command": .string(command),
                    "args": .array(args.map(JSONValue.string)),
                ]
                if !env.isEmpty {
                    entry["env"] = .object(env.mapValues(JSONValue.string))
                }
                if let cwd, !cwd.isEmpty {
                    entry["cwd"] = .string(cwd)
                }
                mcpMap[s.name] = .object(entry)
            case .http(let url, let headers):
                var entry: [String: JSONValue] = ["url": .string(url)]
                if !headers.isEmpty {
                    entry["headers"] = .object(headers.mapValues(JSONValue.string))
                }
                mcpMap[s.name] = .object(entry)
            }
        }
        rootObj["mcpServers"] = .object(mcpMap)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let nextData = try encoder.encode(JSONValue.object(rootObj))
        let nextText = String(decoding: nextData, as: UTF8.self) + "\n"
        let diff = unifiedDiff(old: existingText, new: nextText, path: location.url.path)

        if confirm {
            try FileManager.default.createDirectory(at: location.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try nextText.write(to: location.url, atomically: true, encoding: .utf8)
        }
        return ExportPlan(
            clientName: location.clientName,
            targetPath: location.url.path,
            diff: diff,
            proposedContent: nextText,
            applied: confirm
        )
    }

    public static func unifiedDiff(old: String, new: String, path: String) -> String {
        let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = new.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if oldLines == newLines { return "--- \(path)\n+++ \(path)\n(no changes)" }
        var out = ["--- \(path)", "+++ \(path)"]
        let maxCount = max(oldLines.count, newLines.count)
        for i in 0..<maxCount {
            let o = i < oldLines.count ? oldLines[i] : nil
            let n = i < newLines.count ? newLines[i] : nil
            if o == n {
                if let o { out.append(" \(o)") }
            } else {
                if let o { out.append("-\(o)") }
                if let n { out.append("+\(n)") }
            }
        }
        return out.joined(separator: "\n")
    }
}

// MARK: - MCPHostManager (Connects Servers & Compiles Tools into CommandRegistry + Bus)

@MainActor
public final class MCPHostManager {
    public let storeURL: URL
    public let installRoot: URL
    public let runtimes: HermeticRuntimeManager
    public private(set) var configs: [MCPServerConfig] = []
    public private(set) var descriptorsByServer: [String: [CompiledDescriptor]] = [:]
    /// Latest numeric outputs emitted by hosted MCP tools, keyed by `/mcp/<server>/<tool>` for the Krama Bus.
    public private(set) var busValues: [String: Double] = [:]

    private var clients: [String: MCPHostClient] = [:]
    private weak var registry: CommandRegistry?

    public init(
        storeURL: URL? = nil,
        installRoot: URL? = nil,
        runtimes: HermeticRuntimeManager = HermeticRuntimeManager()
    ) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let kramaDir = appSupport.appendingPathComponent("Krama", isDirectory: true)
        self.storeURL = storeURL ?? kramaDir.appendingPathComponent("mcp-servers.json")
        self.installRoot = installRoot ?? kramaDir.appendingPathComponent("mcp-servers", isDirectory: true)
        self.runtimes = runtimes
        load()
    }

    public func attach(registry: CommandRegistry) {
        self.registry = registry
    }

    public func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else { return }
        configs = decoded
    }

    public func save() {
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(configs) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    public func add(_ config: MCPServerConfig, autoConnect: Bool = false) throws -> [CompiledDescriptor] {
        var clean = config
        clean.name = SchemaCompiler.sanitizeToken(config.name)
        configs.removeAll { $0.name == clean.name }
        configs.append(clean)
        configs.sort { $0.name < $1.name }
        save()
        if autoConnect && clean.enabled {
            return try connect(named: clean.name)
        }
        return []
    }

    public func remove(named rawName: String) {
        let name = SchemaCompiler.sanitizeToken(rawName)
        disconnect(named: name)
        configs.removeAll { $0.name == name }
        save()
    }

    @discardableResult
    public func connect(named rawName: String, timeout: TimeInterval = 10.0) throws -> [CompiledDescriptor] {
        let name = SchemaCompiler.sanitizeToken(rawName)
        guard let cfg = configs.first(where: { $0.name == name }) else {
            throw CommandError("MCP server '\(name)' not found")
        }
        disconnect(named: name)

        let client = MCPHostClient(config: cfg, runtimes: runtimes)
        try client.connect(timeout: timeout)
        let toolsPayload = try client.listTools(timeout: timeout)
        let compiled = SchemaCompiler.compileMCPTools(namespace: name, payload: toolsPayload)

        clients[name] = client
        descriptorsByServer[name] = compiled
        registerCompiledTools(compiled, serverName: name, client: client)
        return compiled
    }

    /// Connects an already-configured server off the main thread so slow stdio/HTTP handshakes
    /// never stall UI rendering or show outputs, then registers its compiled tools on `@MainActor`.
    @discardableResult
    public func connectAsync(named rawName: String, timeout: TimeInterval = 10.0) async throws -> [CompiledDescriptor] {
        let name = SchemaCompiler.sanitizeToken(rawName)
        guard let cfg = configs.first(where: { $0.name == name }) else {
            throw CommandError("MCP server '\(name)' not found")
        }
        disconnect(named: name)
        let rts = runtimes
        let (client, compiled): (MCPHostClient, [CompiledDescriptor]) = try await Task.detached(priority: .userInitiated) {
            let c = MCPHostClient(config: cfg, runtimes: rts)
            try c.connect(timeout: timeout)
            let toolsPayload = try c.listTools(timeout: timeout)
            let descs = SchemaCompiler.compileMCPTools(namespace: name, payload: toolsPayload)
            return (c, descs)
        }.value
        // If another `connectAsync` completed while we were connecting, stop its child process before replacing.
        clients[name]?.disconnect()
        clients[name] = client
        descriptorsByServer[name] = compiled
        registerCompiledTools(compiled, serverName: name, client: client)
        return compiled
    }

    public func disconnect(named rawName: String) {
        let name = SchemaCompiler.sanitizeToken(rawName)
        clients[name]?.disconnect()
        clients.removeValue(forKey: name)
        descriptorsByServer.removeValue(forKey: name)
        registry?.unregister(prefix: "\(name).")
    }

    public func disconnectAll() {
        for name in Array(clients.keys) { disconnect(named: name) }
    }

    public func isConnected(named rawName: String) -> Bool {
        clients[SchemaCompiler.sanitizeToken(rawName)]?.isConnected == true
    }

    public func allDescriptors() -> [CompiledDescriptor] {
        descriptorsByServer.keys.sorted().flatMap { descriptorsByServer[$0] ?? [] }
    }

    /// Registers every compiled MCP tool off-main via `registerAsync` so slow external tool calls
    /// never block rendering, Command Palette, or projectors.
    private func registerCompiledTools(_ descriptors: [CompiledDescriptor], serverName: String, client: MCPHostClient) {
        guard let registry else { return }
        registry.unregister(prefix: "\(serverName).")
        for desc in descriptors {
            let remoteTool = desc.remoteName
            let busAddr = desc.busAddress
            registry.registerAsync(desc.commandSpec) { [weak self, weak client] args in
                guard let client, client.isConnected else {
                    throw CommandError("MCP server '\(serverName)' is not connected")
                }
                let result = try client.callTool(name: remoteTool, arguments: args)
                if let num = Self.extractNumericValue(from: result) {
                    await MainActor.run { [weak self] in
                        self?.busValues[busAddr] = num
                    }
                }
                return result
            }
        }
    }

    private nonisolated static func extractNumericValue(from value: JSONValue) -> Double? {
        if let n = value.numberValue { return n }
        if case .object(let obj) = value {
            if let n = obj["value"]?.numberValue { return n }
            if case .array(let content)? = obj["content"],
               case .object(let first)? = content.first,
               let text = first["text"]?.stringValue {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let n = Double(trimmed), n.isFinite { return n }
                if let data = trimmed.data(using: .utf8),
                   let parsed = try? JSONDecoder().decode(JSONValue.self, from: data),
                   case .object(let inner) = parsed,
                   let n = inner["value"]?.numberValue {
                    return n
                }
            }
        }
        return nil
    }
}
