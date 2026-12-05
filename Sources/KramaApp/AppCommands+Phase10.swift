import Foundation
import KramaCommands
import KramaCore
import KramaRender

extension AppDelegate {
    /// Phase 10: Schema Compiler, MCP Host, Hermetic Runtimes, OSCQuery, Config-Driven App Bridges,
    /// MQTT, Serial, and Firmata commands (`KRAMA_SPEC.md` Phase 10, without ComfyUI).
    ///
    /// Blocking network/subprocess commands (`mcp`, `oscquery`, `bridge`, hosted MCP tools,
    /// OSCQuery reads, OpenAPI calls) register via `registerAsync` so they run off the main thread
    /// without freezing rendering, projectors, or the UI.
    func registerPhase10Commands(_ view: CanvasView) {
        mcpHost.attach(registry: registry)

        // MARK: - 1. MCP Host (`krm mcp ...`)
        registry.registerAsync(CommandSpec(
            "mcp",
            "Manage hosted external MCP servers & hermetic runtimes: list, add, remove, connect, disconnect, tools, search, import, export, runtimes, install-runtime",
            params: [
                CommandParam("action", .string, required: false, "list (default), add, remove, connect, disconnect, tools, search, import, export, runtimes, install-runtime"),
                CommandParam("target", .string, required: false, "server name, registry query, client name (claude/claude-desktop/gemini/project), or runtime (uv/bun)"),
                CommandParam("command", .string, required: false, "stdio executable command (for manual add)"),
                CommandParam("args", .string, required: false, "space-separated stdio arguments (for manual add)"),
                CommandParam("url", .string, required: false, "Streamable HTTP MCP endpoint URL (for HTTP add)"),
                CommandParam("confirm", .bool, required: false, "confirm writing external client config (for export)"),
            ],
            effect: .externalSideEffect
        )) { [weak self] args in
            guard let self else { return .null }
            let action = (args["action"]?.stringValue ?? "list").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let confirm = (args["confirm"] == .bool(true))

            switch action {
            case "list", "":
                return await MainActor.run {
                    .array(self.mcpHost.configs.map { cfg in
                        let transportLabel: String
                        switch cfg.transport {
                        case .stdio(let cmd, let a, _, _): transportLabel = "stdio: \(cmd) \(a.joined(separator: " "))"
                        case .http(let u, _): transportLabel = "http: \(u)"
                        }
                        let toolCount = self.mcpHost.descriptorsByServer[cfg.name]?.count ?? 0
                        return .object([
                            "name": .string(cfg.name),
                            "transport": .string(transportLabel),
                            "connected": .bool(self.mcpHost.isConnected(named: cfg.name)),
                            "tools": .number(Double(toolCount)),
                            "source": .string(cfg.source),
                        ])
                    })
                }

            case "search":
                // Runs off the main thread
                let entries = try MCPRegistryClient.search(query: target)
                return .array(entries.map { e in
                    .object([
                        "name": .string(e.name),
                        "description": .string(e.description),
                        "version": e.version.map(JSONValue.string) ?? .null,
                        "registry_type": e.registryType.map(JSONValue.string) ?? .null,
                        "package": e.packageIdentifier.map(JSONValue.string) ?? .null,
                        "remote_url": e.remoteURL.map(JSONValue.string) ?? .null,
                    ])
                })

            case "add":
                guard !target.isEmpty else {
                    throw CommandError("mcp add needs a server name (registry name, or manual with --command / --url)")
                }
                let installRoot = await MainActor.run { self.mcpHost.installRoot }
                let cfg: MCPServerConfig
                if let url = args["url"]?.stringValue, !url.isEmpty {
                    cfg = MCPServerConfig(name: target, transport: .http(url: url, headers: [:]), source: "manual")
                } else if let cmd = args["command"]?.stringValue, !cmd.isEmpty {
                    let argList = (args["args"]?.stringValue ?? "")
                        .split(whereSeparator: \.isWhitespace).map(String.init)
                    cfg = MCPServerConfig(name: target, transport: .stdio(command: cmd, args: argList, env: [:], cwd: nil), source: "manual")
                } else {
                    // Exact match required: never silently download & execute an unrequested package on a typo.
                    let matches = try MCPRegistryClient.search(query: target, limit: 10)
                    guard let exact = matches.first(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame }) else {
                        if matches.isEmpty {
                            throw CommandError("MCP registry server '\(target)' not found (or specify --command / --url)")
                        }
                        let candidates = matches.prefix(5).map(\.name).joined(separator: ", ")
                        throw CommandError("no exact MCP registry match for '\(target)'. Matching servers: \(candidates)")
                    }
                    cfg = MCPRegistryClient.makeServerConfig(from: exact, installRoot: installRoot)
                }
                _ = try await MainActor.run { try self.mcpHost.add(cfg, autoConnect: false) }
                var connected = false
                var compiledCount = 0
                var connectError: String?
                do {
                    let descs = try await self.mcpHost.connectAsync(named: cfg.name)
                    connected = true
                    compiledCount = descs.count
                } catch {
                    connectError = "\(error)"
                }
                return .object([
                    "name": .string(SchemaCompiler.sanitizeToken(cfg.name)),
                    "connected": .bool(connected),
                    "compiled_commands": .number(Double(compiledCount)),
                    "source": .string(cfg.source),
                    "error": connectError.map(JSONValue.string) ?? .null,
                ])

            case "connect":
                guard !target.isEmpty else { throw CommandError("mcp connect needs a server name") }
                let compiled = try await self.mcpHost.connectAsync(named: target)
                return .object([
                    "name": .string(SchemaCompiler.sanitizeToken(target)),
                    "connected": .bool(true),
                    "commands": .array(compiled.map { .string($0.commandName) }),
                ])

            case "disconnect":
                return await MainActor.run {
                    if target.isEmpty {
                        self.mcpHost.disconnectAll()
                        return .string("disconnected all MCP servers")
                    }
                    self.mcpHost.disconnect(named: target)
                    return .string("disconnected \(target)")
                }

            case "remove", "rm":
                guard !target.isEmpty else { throw CommandError("mcp remove needs a server name") }
                await MainActor.run { self.mcpHost.remove(named: target) }
                return .string("removed \(target)")

            case "tools":
                return await MainActor.run {
                    let list = target.isEmpty
                        ? self.mcpHost.allDescriptors()
                        : (self.mcpHost.descriptorsByServer[SchemaCompiler.sanitizeToken(target)] ?? [])
                    return .array(list.map { d in
                        .object([
                            "command": .string(d.commandName),
                            "remote_tool": .string(d.remoteName),
                            "bus_address": .string(d.busAddress),
                            "summary": .string(d.summary),
                        ])
                    })
                }

            case "import":
                let locs = MCPConfigMigrator.defaultLocations(projectDir: FileManager.default.currentDirectoryPath)
                let found = MCPConfigMigrator.importServers(from: locs)
                await MainActor.run {
                    for cfg in found {
                        _ = try? self.mcpHost.add(cfg, autoConnect: false)
                    }
                }
                return .object([
                    "imported": .number(Double(found.count)),
                    "servers": .array(found.map { .string($0.name) }),
                ])

            case "export":
                let client = target.isEmpty ? "claude" : target.lowercased()
                let locs = MCPConfigMigrator.defaultLocations(projectDir: FileManager.default.currentDirectoryPath)
                guard let loc = locs.first(where: { $0.clientName == client }) else {
                    throw CommandError("mcp export client must be one of: claude, claude-desktop, gemini, project")
                }
                let configs = await MainActor.run { self.mcpHost.configs }
                let plan = try MCPConfigMigrator.exportServers(configs, to: loc, confirm: confirm)
                return .object([
                    "client": .string(plan.clientName),
                    "path": .string(plan.targetPath),
                    "applied": .bool(plan.applied),
                    "note": .string(plan.applied ? "Export written." : "Preview only — re-run with --confirm to apply."),
                    "diff": .string(plan.diff),
                ])

            case "runtimes":
                let runtimes = await MainActor.run { self.mcpHost.runtimes }
                return .array(runtimes.allStatuses().map { st in
                    .object([
                        "runtime": .string(st.kind.rawValue),
                        "pinned_version": .string(st.pinnedVersion),
                        "installed": .bool(st.installed),
                        "binary_path": st.binaryPath.map(JSONValue.string) ?? .null,
                        "install_dir": .string(st.installDirectory),
                        "sha256": st.sha256.map(JSONValue.string) ?? .null,
                    ])
                })

            case "install-runtime":
                guard let kind = HermeticRuntimeManager.RuntimeKind(rawValue: target.lowercased()) else {
                    throw CommandError("mcp install-runtime target must be 'uv' or 'bun'")
                }
                let runtimes = await MainActor.run { self.mcpHost.runtimes }
                let st = try runtimes.install(kind)
                return .object([
                    "runtime": .string(st.kind.rawValue),
                    "pinned_version": .string(st.pinnedVersion),
                    "installed": .bool(st.installed),
                    "binary_path": st.binaryPath.map(JSONValue.string) ?? .null,
                    "sha256": st.sha256.map(JSONValue.string) ?? .null,
                ])

            default:
                throw CommandError("mcp action must be list, add, remove, connect, disconnect, tools, search, import, export, runtimes, or install-runtime")
            }
        }

        // MARK: - 2. OSCQuery Server & Browser (`krm oscquery ...`)
        registry.registerAsync(CommandSpec(
            "oscquery",
            "Control Krama's OSCQuery server or browse & compile an external OSCQuery tree: status, start, stop, tree, browse, connect",
            params: [
                CommandParam("action", .string, required: false, "status (default), start, stop, tree, browse, connect"),
                CommandParam("url", .string, required: false, "remote OSCQuery URL (e.g. http://127.0.0.1:9980) or node path for tree"),
                CommandParam("name", .string, required: false, "namespace prefix for compiled remote commands (default: remote)"),
            ],
            effect: .externalSideEffect
        )) { [weak self, weak view] args in
            guard let self, let view else { return .null }
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            let urlArg = args["url"]?.stringValue ?? ""
            let nameArg = args["name"]?.stringValue ?? "remote"

            switch action {
            case "status", "":
                return await MainActor.run {
                    .object([
                        "running": .bool(view.oscQueryServer?.isRunning == true),
                        "port": .number(Double(view.oscQueryServer?.port ?? 0)),
                        "url": .string(view.oscQueryServer?.isRunning == true ? "http://127.0.0.1:\(view.oscQueryServer?.port ?? 0)/" : ""),
                        "osc_in_port": .number(Double(view.config.oscInPort)),
                        "error": view.oscQueryProblem.map(JSONValue.string) ?? .null,
                    ])
                }

            case "start":
                return await MainActor.run {
                    view.startOSCQuery()
                    return .object([
                        "running": .bool(view.oscQueryServer?.isRunning == true),
                        "port": .number(Double(view.oscQueryServer?.port ?? 0)),
                    ])
                }

            case "stop":
                await MainActor.run { view.stopOSCQuery() }
                return .string("OSCQuery server stopped")

            case "tree":
                return try await MainActor.run {
                    let root = view.buildOSCQueryTree()
                    let targetNode = urlArg.isEmpty ? root : (root.lookup(path: urlArg) ?? root)
                    let data = try JSONSerialization.data(withJSONObject: targetNode.toDictionary(), options: [.sortedKeys])
                    return try JSONDecoder().decode(JSONValue.self, from: data)
                }

            case "browse":
                guard !urlArg.isEmpty else { throw CommandError("oscquery browse needs a URL, e.g. http://127.0.0.1:9980") }
                // Runs off the main thread
                let raw = try OSCQueryClient.fetchRawTree(baseURL: urlArg)
                let tree = try JSONDecoder().decode(JSONValue.self, from: raw)
                let compiled = SchemaCompiler.compileOSCQueryTree(namespace: nameArg, tree: tree)
                return .object([
                    "url": .string(urlArg),
                    "count": .number(Double(compiled.count)),
                    "descriptors": .array(compiled.map { d in
                        .object([
                            "command": .string(d.commandName),
                            "osc_path": .string(d.remoteName),
                            "bus_address": .string(d.busAddress),
                            "type": .string(d.routing["osc_type"] ?? "f"),
                        ])
                    }),
                ])

            case "connect":
                guard !urlArg.isEmpty else { throw CommandError("oscquery connect needs a URL, e.g. http://127.0.0.1:9980") }
                let compiled = try await self.connectOSCQueryBridgeAsync(namespace: nameArg, baseURL: urlArg, view: view)
                return .object([
                    "namespace": .string(SchemaCompiler.sanitizeToken(nameArg)),
                    "commands": .array(compiled.map { .string($0.commandName) }),
                ])

            default:
                throw CommandError("oscquery action must be status, start, stop, tree, browse, or connect")
            }
        }

        // MARK: - 3. Config-Driven App Bridges (`krm bridge ...`)
        registry.registerAsync(CommandSpec(
            "bridge",
            "Config-driven app bridges (Rhino, TouchDesigner, Blender, Godot, Unreal, Unity, Figma) + OpenAPI schema compiler: presets, list, add, connect, disconnect, remove, openapi",
            params: [
                CommandParam("action", .string, required: false, "list (default), presets, add, connect, disconnect, remove, openapi"),
                CommandParam("name", .string, required: false, "preset or bridge id (td, rhino, blender, godot, unreal, unity, figma, or custom)"),
                CommandParam("endpoint", .string, required: false, "override endpoint URL (e.g. OpenAPI JSON URL, OSCQuery URL, MCP HTTP URL, or OSC host:port)"),
            ],
            effect: .externalSideEffect
        )) { [weak self, weak view] args in
            guard let self, let view else { return .null }
            let action = (args["action"]?.stringValue ?? "list").lowercased()
            let name = args["name"]?.stringValue ?? ""
            let endpointOverride = args["endpoint"]?.stringValue

            switch action {
            case "presets":
                return .array(AppBridgePresets.all.map(Self.bridgeJSON))

            case "list", "":
                return await MainActor.run {
                    .array(self.bridgeStore.bridges.map { b in
                        var obj = Self.bridgeDict(b)
                        obj["active"] = .bool(self.activeBridgeNamespaces.contains(b.id))
                        return .object(obj)
                    })
                }

            case "add":
                guard !name.isEmpty else { throw CommandError("bridge add needs a preset name (td, rhino, blender, godot, unreal, unity, figma)") }
                guard var cfg = AppBridgePresets.preset(id: name) else {
                    throw CommandError("unknown bridge preset '\(name)'. Run `krm bridge presets` to list available bridges.")
                }
                if let endpointOverride, !endpointOverride.isEmpty { cfg.endpoint = endpointOverride }
                let saved = cfg
                await MainActor.run { self.bridgeStore.upsert(saved) }
                return Self.bridgeJSON(saved)

            case "connect":
                guard !name.isEmpty else { throw CommandError("bridge connect needs a bridge name (e.g. td, rhino, blender, unreal)") }
                let resolved: AppBridgeConfig = try await MainActor.run {
                    let preset = AppBridgePresets.preset(id: name)
                    let stored = self.bridgeStore.bridge(id: name)
                    guard var r = stored ?? preset else {
                        throw CommandError("unknown bridge '\(name)'. Run `krm bridge presets` to list available presets.")
                    }
                    if endpointOverride == nil, r.id == "td", r.controlKind == .oscQuery, r.endpoint == "http://127.0.0.1:9980", let preset {
                        r = preset
                    }
                    if let endpointOverride, !endpointOverride.isEmpty {
                        r.endpoint = endpointOverride
                        if r.id == "td" {
                            if endpointOverride.hasPrefix("http://") || endpointOverride.hasPrefix("https://") {
                                r.controlKind = endpointOverride.hasSuffix("/mcp") ? .mcpHTTP : .oscQuery
                            } else {
                                r.controlKind = .osc
                            }
                        }
                    }
                    self.bridgeStore.upsert(r)
                    return r
                }
                let commands = try await self.connectBridgeAsync(resolved, view: view)
                return .object([
                    "bridge": .string(resolved.id),
                    "control": .string(resolved.controlKind.rawValue),
                    "endpoint": .string(resolved.endpoint),
                    "texture": .string(resolved.textureRoute.rawValue),
                    "commands": .array(commands.map(JSONValue.string)),
                ])

            case "disconnect":
                guard !name.isEmpty else { throw CommandError("bridge disconnect needs a bridge name") }
                let ns = SchemaCompiler.sanitizeToken(name)
                await MainActor.run {
                    self.mcpHost.disconnect(named: ns)
                    self.registry.unregister(prefix: "\(ns).")
                    self.activeBridgeNamespaces.remove(ns)
                }
                return .string("disconnected bridge \(ns)")

            case "remove", "rm":
                guard !name.isEmpty else { throw CommandError("bridge remove needs a bridge name") }
                let ns = SchemaCompiler.sanitizeToken(name)
                await MainActor.run {
                    self.mcpHost.disconnect(named: ns)
                    self.registry.unregister(prefix: "\(ns).")
                    self.activeBridgeNamespaces.remove(ns)
                    _ = self.bridgeStore.remove(id: ns)
                }
                return .string("removed bridge \(ns)")

            case "openapi":
                guard !name.isEmpty, let specURL = endpointOverride, !specURL.isEmpty else {
                    throw CommandError("bridge openapi requires <name> and --endpoint <openapi.json URL or file path>")
                }
                let compiled = try await self.connectOpenAPIBridgeAsync(namespace: name, specSource: specURL)
                return .object([
                    "namespace": .string(SchemaCompiler.sanitizeToken(name)),
                    "commands": .array(compiled.map { .string($0.commandName) }),
                ])

            default:
                throw CommandError("bridge action must be presets, list, add, connect, disconnect, remove, or openapi")
            }
        }

        // MARK: - 4. MQTT Client (`krm mqtt ...`)
        registry.register(CommandSpec(
            "mqtt",
            "Connect to an MQTT broker with wildcard topics feeding /mqtt/<topic> onto the Bus: status, connect, disconnect, subscribe, publish, values",
            params: [
                CommandParam("action", .string, required: false, "status (default), connect, disconnect, subscribe, publish, values"),
                CommandParam("target", .string, required: false, "broker host (for connect), topic filter (for subscribe), or topic (for publish)"),
                CommandParam("value", .string, required: false, "port (for connect) or payload message (for publish)"),
            ],
            effect: .externalSideEffect
        )) { args in
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let val = args["value"]?.stringValue ?? ""

            switch action {
            case "status", "":
                return .object([
                    "connected": .bool(view.mqtt.isConnected),
                    "status": .string(view.mqtt.status),
                    "subscriptions": .array(view.mqtt.subscriptions.map(JSONValue.string)),
                    "recent_topics": .array(view.mqtt.recentTopics.map(JSONValue.string)),
                ])
            case "connect":
                let host = target.isEmpty ? "127.0.0.1" : target
                let port = UInt16(val) ?? 1883
                view.mqtt.connect(host: host, port: port)
                return .string("connecting MQTT to \(host):\(port)")
            case "disconnect":
                view.mqtt.disconnect()
                return .string("MQTT disconnected")
            case "subscribe":
                guard !target.isEmpty else { throw CommandError("mqtt subscribe needs a topic filter (supports + and # wildcards)") }
                view.mqtt.subscribe(filter: target)
                return .string("subscribed to \(target)")
            case "publish":
                guard !target.isEmpty else { throw CommandError("mqtt publish needs a topic and value") }
                view.mqtt.publish(topic: target, message: val)
                return .string("published '\(val)' to \(target)")
            case "values":
                return .object(view.mqtt.allValues.mapValues(JSONValue.number))
            default:
                throw CommandError("mqtt action must be status, connect, disconnect, subscribe, publish, or values")
            }
        }

        // MARK: - 5. Serial & Firmata Hardware Sources (`krm serial ...`)
        registry.register(CommandSpec(
            "serial",
            "Auto-detect USB serial / Arduino Firmata devices feeding /serial/<port>/<ch> onto the Bus: ports, status, connect, disconnect, values, send, firmata",
            params: [
                CommandParam("action", .string, required: false, "ports (default), status, connect, disconnect, values, send, firmata"),
                CommandParam("port", .string, required: false, "device path under /dev/ (e.g. /dev/cu.usbmodem14101)"),
                CommandParam("mode", .string, required: false, "auto (default), json, csv, or firmata (for connect), or message text (for send)"),
                CommandParam("baud", .number, required: false, "baud rate (default 57600) or Firmata pin (for firmata)"),
                CommandParam("value", .number, required: false, "0...1 value for firmata analog write"),
                CommandParam("confirm", .bool, required: false, "required explicit confirmation before writing to serial hardware"),
            ],
            effect: .externalSideEffect
        )) { args in
            let action = (args["action"]?.stringValue ?? "ports").lowercased()
            let port = args["port"]?.stringValue ?? ""
            let modeStr = args["mode"]?.stringValue ?? "auto"
            let confirm = (args["confirm"] == .bool(true))

            switch action {
            case "ports", "":
                return .array(SerialParser.discoverPorts().map(JSONValue.string))
            case "status":
                return .object([
                    "discovered": .array(SerialParser.discoverPorts().map(JSONValue.string)),
                    "connected": .array(view.serialIO.connectedPorts.map(JSONValue.string)),
                    "recent_channels": .array(view.serialIO.recentChannels.map(JSONValue.string)),
                    "error": view.serialIO.lastError.map(JSONValue.string) ?? .null,
                ])
            case "connect":
                let chosen = port.isEmpty ? (SerialParser.discoverPorts().first ?? "") : port
                guard !chosen.isEmpty else { throw CommandError("no USB serial port found under /dev/cu.usbmodem* or /dev/cu.usbserial*") }
                let resolvedChosen = URL(fileURLWithPath: chosen).standardizedFileURL.path
                if view.activeDraftStreamTask != nil, view.activeDraftStreamPort == resolvedChosen {
                    throw CommandError("serial port '\(resolvedChosen)' is currently streaming G-code; wait for completion or run 'draft @sel stop' first")
                }
                let baud = Int(clampingRounded: args["baud"]?.numberValue ?? 57600, to: 50...4_000_000)
                let mode = SerialParser.Mode(rawValue: modeStr.lowercased()) ?? .auto
                try view.serialIO.connect(portPath: chosen, baud: baud, mode: mode)
                return .object([
                    "port": .string(chosen),
                    "slug": .string(SerialParser.portSlug(for: chosen)),
                    "baud": .number(Double(baud)),
                    "mode": .string(mode.rawValue),
                ])
            case "disconnect":
                if port.isEmpty {
                    view.serialIO.disconnectAll()
                    return .string("disconnected all serial ports")
                }
                view.serialIO.disconnect(portPath: port)
                return .string("disconnected \(port)")
            case "values":
                return .object(view.serialIO.allValues.mapValues(JSONValue.number))
            case "send":
                guard !port.isEmpty else { throw CommandError("serial send needs --port /dev/cu....") }
                let payload = Data((modeStr + "\n").utf8)
                let bytes = try view.serialIO.send(data: payload, toPort: port, confirm: confirm)
                return .object(["port": .string(port), "bytes_written": .number(Double(bytes))])
            case "firmata":
                guard !port.isEmpty else { throw CommandError("serial firmata needs --port /dev/cu....") }
                let pin = Int(clampingRounded: args["baud"]?.numberValue ?? 0, to: 0...15)
                let v = args["value"]?.numberValue ?? 0.0
                let pkt = SerialParser.encodeFirmataAnalogWrite(pin: pin, unitValue: v)
                let bytes = try view.serialIO.send(data: pkt, toPort: port, confirm: confirm)
                return .object(["port": .string(port), "pin": .number(Double(pin)), "bytes_written": .number(Double(bytes))])
            default:
                throw CommandError("serial action must be ports, status, connect, disconnect, values, send, or firmata")
            }
        }
    }

    // MARK: - Schema Compiler Live Connectors (Off-Main Network Execution)

    nonisolated func connectBridgeAsync(_ bridge: AppBridgeConfig, view: CanvasView) async throws -> [String] {
        let ns = SchemaCompiler.sanitizeToken(bridge.id)
        switch bridge.controlKind {
        case .mcpStdio:
            guard let cmd = bridge.command, !cmd.isEmpty else {
                throw CommandError("bridge '\(bridge.id)' has no stdio command configured")
            }
            let cfg = MCPServerConfig(name: ns, transport: .stdio(command: cmd, args: bridge.args, env: [:], cwd: nil), source: "bridge:\(bridge.id)")
            _ = try await MainActor.run { try self.mcpHost.add(cfg, autoConnect: false) }
            let descs = try await self.mcpHost.connectAsync(named: ns)
            await MainActor.run { _ = self.activeBridgeNamespaces.insert(ns) }
            return descs.map(\.commandName)
        case .mcpHTTP:
            let cfg = MCPServerConfig(name: ns, transport: .http(url: bridge.endpoint, headers: [:]), source: "bridge:\(bridge.id)")
            _ = try await MainActor.run { try self.mcpHost.add(cfg, autoConnect: false) }
            let descs = try await self.mcpHost.connectAsync(named: ns)
            await MainActor.run { _ = self.activeBridgeNamespaces.insert(ns) }
            return descs.map(\.commandName)
        case .oscQuery:
            let descs = try await connectOSCQueryBridgeAsync(namespace: ns, baseURL: bridge.endpoint, view: view)
            await MainActor.run { _ = self.activeBridgeNamespaces.insert(ns) }
            return descs.map(\.commandName)
        case .openAPI:
            let descs = try await connectOpenAPIBridgeAsync(namespace: ns, specSource: bridge.endpoint)
            await MainActor.run { _ = self.activeBridgeNamespaces.insert(ns) }
            return descs.map(\.commandName)
        case .osc:
            let parts = bridge.endpoint.split(separator: ":")
            let host = parts.first.map(String.init) ?? "127.0.0.1"
            let port = parts.count > 1 ? (UInt16(parts[1]) ?? 9000) : 9000
            let sender = OSCSender()
            let cmdName = "\(ns).send"
            await MainActor.run {
                self.registry.register(CommandSpec(
                    cmdName,
                    "Send an OSC message to \(bridge.displayName) (\(host):\(port))",
                    params: [
                        CommandParam("address", .string, "OSC address, e.g. /player/speed"),
                        CommandParam("value", .number, "numeric value"),
                    ],
                    effect: .externalSideEffect
                )) { args in
                    let addr = args["address"]?.stringValue ?? "/krama"
                    let val = args["value"]?.numberValue ?? 0
                    sender.send(address: addr, value: val, type: .float, host: host, port: port)
                    return .object(["sent": .string(addr), "value": .number(val), "host": .string(host), "port": .number(Double(port))])
                }
                self.activeBridgeNamespaces.insert(ns)
            }
            return [cmdName]
        }
    }

    @discardableResult
    nonisolated func connectOSCQueryBridgeAsync(namespace rawNS: String, baseURL: String, view: CanvasView) async throws -> [CompiledDescriptor] {
        let ns = SchemaCompiler.sanitizeToken(rawNS)
        // Perform both HTTP requests off the main thread
        let rawTree = try OSCQueryClient.fetchRawTree(baseURL: baseURL)
        let tree = try JSONDecoder().decode(JSONValue.self, from: rawTree)
        let hostInfo = try? OSCQueryClient.fetchHostInfo(baseURL: baseURL)
        let compiled = SchemaCompiler.compileOSCQueryTree(namespace: ns, tree: tree)

        let defaultOscOutPort = await MainActor.run { UInt16(view.config.oscOutPort) }
        let targetHost = hostInfo?.oscIP ?? (URL(string: baseURL)?.host ?? "127.0.0.1")
        let targetPort = (hostInfo?.oscPort ?? 0) > 0 ? hostInfo!.oscPort : defaultOscOutPort
        let sender = OSCSender()

        await MainActor.run {
            self.registry.unregister(prefix: "\(ns).")
            for desc in compiled {
                let oscPath = desc.remoteName
                self.registry.registerAsync(desc.commandSpec) { args in
                    if let num = args["value"]?.numberValue {
                        sender.send(address: oscPath, value: num, type: .float, host: targetHost, port: targetPort)
                        return .object(["osc_path": .string(oscPath), "sent": .number(num)])
                    } else if case .bool(let b)? = args["value"] {
                        sender.send(address: oscPath, value: b ? 1 : 0, type: .bool, host: targetHost, port: targetPort)
                        return .object(["osc_path": .string(oscPath), "sent": .bool(b)])
                    } else {
                        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
                        let data = try OSCQueryClient.fetchRawTree(baseURL: "\(trimmedBase)\(oscPath)?VALUE")
                        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
                    }
                }
            }
        }
        return compiled
    }

    @discardableResult
    nonisolated func connectOpenAPIBridgeAsync(namespace rawNS: String, specSource: String) async throws -> [CompiledDescriptor] {
        let ns = SchemaCompiler.sanitizeToken(rawNS)
        let data: Data
        if specSource.hasPrefix("http://") || specSource.hasPrefix("https://") {
            let candidate = specSource.hasSuffix(".json") ? specSource : (specSource.hasSuffix("/") ? "\(specSource)openapi.json" : "\(specSource)/openapi.json")
            guard let url = URL(string: candidate) else { throw CommandError("invalid OpenAPI URL '\(candidate)'") }
            do {
                data = try SyncHTTP.get(url: url, accept: "application/json", timeout: 10.0)
            } catch {
                throw CommandError("OpenAPI spec fetch failed: \(error.localizedDescription)")
            }
        } else {
            data = try Data(contentsOf: URL(fileURLWithPath: specSource))
        }
        let doc = try JSONDecoder().decode(JSONValue.self, from: data)
        let compiled = SchemaCompiler.compileOpenAPI(namespace: ns, document: doc)
        let fallbackBase = (specSource.hasPrefix("http://") || specSource.hasPrefix("https://"))
            ? (URL(string: specSource).map { "\($0.scheme ?? "http")://\($0.host ?? "127.0.0.1")\($0.port.map { ":\($0)" } ?? "")" } ?? "")
            : ""

        await MainActor.run {
            self.registry.unregister(prefix: "\(ns).")
            for desc in compiled {
                let method = desc.routing["method"] ?? "GET"
                let pathTemplate = desc.routing["path"] ?? "/"
                let base = (desc.routing["base_url"]?.isEmpty == false ? desc.routing["base_url"]! : fallbackBase)
                let bodyKeySet = Set((desc.routing["body_keys"] ?? "").split(separator: ",").map(String.init))

                self.registry.registerAsync(desc.commandSpec) { args in
                    var resolvedPath = pathTemplate
                    var queryItems: [URLQueryItem] = []
                    var bodyObj: [String: JSONValue] = [:]
                    for (k, v) in args {
                        let placeholder = "{\(k)}"
                        if resolvedPath.contains(placeholder) {
                            resolvedPath = resolvedPath.replacingOccurrences(of: placeholder, with: Self.stringRep(v))
                        } else if bodyKeySet.contains(k) {
                            bodyObj[k] = v
                        } else if method == "GET" || method == "DELETE" {
                            queryItems.append(URLQueryItem(name: k, value: Self.stringRep(v)))
                        } else {
                            bodyObj[k] = v
                        }
                    }
                    let cleanBase = base.hasSuffix("/") ? String(base.dropLast()) : base
                    guard var comps = URLComponents(string: cleanBase + resolvedPath) else {
                        throw CommandError("OpenAPI command '\(desc.commandName)' has invalid URL '\(cleanBase + resolvedPath)'")
                    }
                    if !queryItems.isEmpty { comps.queryItems = queryItems }
                    guard let url = comps.url else { throw CommandError("failed to construct URL for \(desc.commandName)") }
                    var req = URLRequest(url: url, timeoutInterval: 10.0)
                    req.httpMethod = method
                    if !bodyObj.isEmpty {
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        req.httpBody = try JSONEncoder().encode(JSONValue.object(bodyObj))
                    }
                    let result: SyncHTTP.Result
                    do {
                        result = try SyncHTTP.send(req, timeout: 10.0)
                    } catch {
                        throw CommandError("OpenAPI \(desc.commandName): \(error.localizedDescription)")
                    }
                    if let http = result.response, !(200...299).contains(http.statusCode) {
                        let text = String(decoding: result.data, as: UTF8.self)
                        throw CommandError("OpenAPI HTTP \(http.statusCode): \(text)")
                    }
                    guard !result.data.isEmpty else { return .null }
                    return (try? JSONDecoder().decode(JSONValue.self, from: result.data))
                        ?? .string(String(decoding: result.data, as: UTF8.self))
                }
            }
        }
        return compiled
    }

    private nonisolated static func stringRep(_ v: JSONValue) -> String {
        switch v {
        case .string(let s): return s
        case .number(let n):
            if let i = Int(exactly: n) { return String(i) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return ""
        }
    }

    private nonisolated static func bridgeDict(_ b: AppBridgeConfig) -> [String: JSONValue] {
        [
            "id": .string(b.id),
            "name": .string(b.displayName),
            "control": .string(b.controlKind.rawValue),
            "endpoint": .string(b.endpoint),
            "texture": .string(b.textureRoute.rawValue),
            "file_exchange": b.fileExchange.map(JSONValue.string) ?? .null,
            "notes": .string(b.notes),
        ]
    }

    private nonisolated static func bridgeJSON(_ b: AppBridgeConfig) -> JSONValue {
        .object(bridgeDict(b))
    }
}
