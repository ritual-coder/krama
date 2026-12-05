import Foundation

/// Krama as an MCP server over stdio (KRAMA_SPEC.md Phase 4 item 1, `krm mcp-stdio`).
///
/// It knows no commands itself, like `krm`: every command the running app describes
/// (`commands`) becomes an MCP tool, with its parameters as a JSON schema, and a tool call is
/// sent on to the app. `call` does the sending, so this can be tested without the app.
///
/// One JSON-RPC message per line in, one per line out (MCP's stdio transport). Notifications
/// get no answer. A command that fails comes back as a tool result marked as an error, so the
/// agent reads why; protocol mistakes come back as JSON-RPC errors.
public struct MCPServer: @unchecked Sendable {
    /// Protocol versions this server speaks, newest first.
    public static let versions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// Send one command to the app: (method, params) to result, throwing `CommandError`.
    let call: (String, [String: JSONValue]) throws -> JSONValue
    /// Where relative file paths are taken from: the agent's folder, not the app's.
    let workingDirectory: String
    let version: String

    public init(workingDirectory: String, version: String = "0.1",
                call: @escaping (String, [String: JSONValue]) throws -> JSONValue) {
        self.call = call; self.workingDirectory = workingDirectory; self.version = version
    }

    private struct Request: Decodable {
        var id: JSONValue?
        var method: String?
        var params: [String: JSONValue]?
    }

    /// Answer one message; nil for a notification (no id) or a response from the client.
    public func handle(_ line: Data) -> Data? {
        guard let request = try? JSONDecoder().decode(Request.self, from: line) else {
            return encode(["jsonrpc": .string("2.0"), "id": .null,
                           "error": .object(["code": .number(Double(CommandError.parseError)), "message": .string("not a JSON-RPC message")])])
        }
        guard let id = request.id, id != .null, let method = request.method else { return nil }
        do {
            return encode(["jsonrpc": .string("2.0"), "id": id, "result": try answer(method, request.params ?? [:])])
        } catch let e as CommandError {
            return encode(["jsonrpc": .string("2.0"), "id": id,
                           "error": .object(["code": .number(Double(e.code)), "message": .string(e.message)])])
        } catch {
            return encode(["jsonrpc": .string("2.0"), "id": id,
                           "error": .object(["code": .number(Double(CommandError.failed)), "message": .string("\(error)")])])
        }
    }

    private static let aliases: [(name: String, underscore: String, target: String, spec: CommandSpec)] = [
        ("canvas.capture_frame", "canvas_capture_frame", "screenshot",
         CommandSpec("canvas.capture_frame", "Capture a PNG frame of the whole canvas or a single node",
                     params: [CommandParam("node", .string, required: false, "one pane's picture instead of the whole canvas"),
                              CommandParam("out", .path, required: false, "where to save the PNG")], effect: .editsGraph)),
        ("canvas.inspect_graph", "canvas_inspect_graph", "inspect",
         CommandSpec("canvas.inspect_graph", "Inspect a single node or the entire scene graph and its settings",
                     params: [CommandParam("node", .string, required: false, "node name, or @sel (omit for full graph)")], effect: .readOnly)),
        ("canvas.capture_passes", "canvas_capture_passes", "capture_passes",
         CommandSpec("canvas.capture_passes", "Capture Depth, Normal, Edge, and Cryptomatte/ID pass PNGs from the 3D Stage",
                     params: [CommandParam("dir", .string, required: false, "output directory path")], effect: .editsGraph)),
        ("canvas.diagnostics", "canvas_diagnostics", "probe",
         CommandSpec("canvas.diagnostics", "Read frame rate, frame time, and per-node cook timing diagnostics",
                     params: [CommandParam("node", .string, required: false, "node name, or @sel (omit for all nodes)")], effect: .readOnly)),
    ]

    private func answer(_ method: String, _ params: [String: JSONValue]) throws -> JSONValue {
        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.stringValue ?? ""
            return .object([
                "protocolVersion": .string(Self.versions.contains(asked) ? asked : Self.versions[0]),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                    "resources": .object(["subscribe": .bool(false), "listChanged": .bool(false)]),
                ]),
                "serverInfo": .object(["name": .string("krama"), "version": .string(version)]),
                "instructions": .string("Krama is a live visuals & 3D PBR node-graph studio. Each tool is a `krm` command. "
                    + "IMPORTANT: Krama has rich built-in nodes — ALWAYS use the `node` tool (`action: \"list\"` to inspect all kinds, `action: \"add\", kind: \"...\"` to create) BEFORE writing custom shaders. "
                    + "Built-in kinds include: Signal/Control (`lfo`, `clock`, `time`, `value`, `random`, `sequencer`, `math`, `smooth`, `trigger`, `envelope`, `spread`), "
                    + "2D/Texture (`noise`, `ramp`, `shape2d`, `color`, `mask`, `blend`, `mix`), "
                    + "3D Spatial/Satin PBR (`shape3d`, `text3d`, `clone`, `array3d`, `cam3d`, `light3d`, `env3d`, `mat3d`, `render3d`, `pass3d`, `splat`, `draft`, `stage`, `surface`), "
                    + "Show/IO (`cue`, `output`, `vision`, `syphon-in`, `syphon-out`, `ndi-in`, `ndi-out`). "
                    + "Core workflow: `ls` lists panes, `node` creates built-in nodes, `connect` wires ANY port type — texture, geometry, data (`mat3d`->`material`, `cam3d`->`camera`), and multi-AOV outputs via `node:port` (`render3d:depth`). "
                    + "IMPORTANT 3D SCENE RULE: Leave `render3d.geometry` UNWIRED to render ALL visible 3D objects (`shape3d`, `text3d`, `clone`, `array3d`), lights (`light3d`), and environments (`env3d`) together in one shared Satin PBR scene with real inter-object shadows. Only wire `render3d.geometry` to isolate a single mesh — never stack separate `render3d` nodes to combine multiple meshes in the same scene. "
                    + "`light3d` and `env3d` nodes illuminate 3D Stage (`SATIN PBR`) and `render3d` automatically without needing a light input wire. "
                    + "`render3d` and `mix` support native `resolution` presets (`1080×1080 (1:1 Square)`, `1080×1920 (9:16 Vertical)`, `1920×1080 (16:9)`, `Custom` `width`/`height`). "
                    + "`patch` drives parameters from signals (`/sig/<node>/out`), `pipe` builds chained stages in one call, "
                    + "`get` inspects params, `edit` sets params, `canvas.capture_frame` screenshots any node, `canvas.inspect_graph` dumps the full graph, and `canvas.diagnostics` reports FPS/cook times."),
            ])
        case "ping":
            return .object([:])
        case "resources/list":
            var list: [JSONValue] = [
                .object([
                    "uri": .string("krama://commands"),
                    "name": .string("Krama Commands"),
                    "description": .string("Every available krm command and parameter schema"),
                    "mimeType": .string("application/json"),
                ])
            ]
            if (try? specs().contains(where: { $0.name == "inspect" })) == true {
                list.insert(.object([
                    "uri": .string("krama://graph"),
                    "name": .string("Live Canvas Graph"),
                    "description": .string("Current scene graph, pane settings, inputs, drives, errors, and snapshots"),
                    "mimeType": .string("application/json"),
                ]), at: 0)
            }
            return .object(["resources": .array(list)])
        case "resources/read":
            guard let uri = params["uri"]?.stringValue else {
                throw CommandError("resources/read needs a uri", code: CommandError.invalidParams)
            }
            let payload: JSONValue
            switch uri {
            case "krama://graph":
                payload = try call("inspect", [:])
            case "krama://commands":
                payload = try call("commands", [:])
            default:
                throw CommandError("unknown resource '\(uri)'", code: CommandError.invalidParams)
            }
            return .object(["contents": .array([
                .object([
                    "uri": .string(uri),
                    "mimeType": .string("application/json"),
                    "text": .string(Self.text(payload)),
                ])
            ])])
        case "tools/list":
            let allSpecs = try specs()
            let available = Set(allSpecs.map(\.name))
            var tools = allSpecs.map(tool)
            if available.contains("probe") {
                tools += Self.aliases.filter { available.contains($0.target) }.map { tool($0.spec) }
            }
            return .object(["tools": .array(tools)])
        case "tools/call":
            guard let name = params["name"]?.stringValue else { throw CommandError("tools/call needs a name", code: CommandError.invalidParams) }
            let allSpecs = try specs()
            let available = Set(allSpecs.map(\.name))
            let resolved: (target: String, spec: CommandSpec)
            if let direct = allSpecs.first(where: { $0.name == name }) {
                resolved = (direct.name, direct)
            } else if let alias = Self.aliases.first(where: { ($0.name == name || $0.underscore == name) && available.contains($0.target) }) {
                resolved = (alias.target, alias.spec)
            } else {
                throw CommandError("unknown tool '\(name)'", code: CommandError.invalidParams)
            }
            var arguments: [String: JSONValue] = [:]
            if case .object(let given)? = params["arguments"] { arguments = given }
            for param in resolved.spec.params where param.kind == .path {  // relative to the agent's folder, as krm does
                if case .string(let path)? = arguments[param.name] { arguments[param.name] = .string(absolute(path)) }
            }
            do {
                let result = try call(resolved.target, arguments)
                // A picture (`screenshot`): handed to the agent as an image it can look at.
                if case .object(let picture) = result, case .string(let base64)? = picture["png"] {
                    return .object(["content": .array([
                        .object(["type": .string("image"), "data": .string(base64), "mimeType": .string("image/png")]),
                        .object(["type": .string("text"), "text": .string("Screenshot of \(picture["of"]?.stringValue ?? "the canvas")")]),
                    ]), "isError": .bool(false)])
                }
                return .object(["content": .array([.object(["type": .string("text"), "text": .string(Self.text(result))])]),
                                "isError": .bool(false)])
            } catch let e as CommandError {
                return .object(["content": .array([.object(["type": .string("text"), "text": .string(e.message)])]),
                                "isError": .bool(true)])
            }
        default:
            throw CommandError("unknown method '\(method)'", code: CommandError.unknownCommand)
        }
    }

    /// The app's commands, asked for each time: the app may have been restarted meanwhile.
    private func specs() throws -> [CommandSpec] {
        let raw = try call("commands", [:])
        return try JSONDecoder().decode([CommandSpec].self, from: JSONEncoder().encode(raw))
    }

    /// A command as an MCP tool: its parameters as a JSON schema, and hints from its effect.
    func tool(_ spec: CommandSpec) -> JSONValue {
        var properties: [String: JSONValue] = [:]
        for param in spec.params {
            let type: String
            switch param.kind {
            case .string, .path: type = "string"
            case .number: type = "number"
            case .bool: type = "boolean"
            }
            properties[param.name] = .object(["type": .string(type),
                                              "description": .string(param.kind == .path ? param.summary + " (a file path)" : param.summary)])
        }
        return .object([
            "name": .string(spec.name),
            "description": .string(spec.summary),
            "inputSchema": .object(["type": .string("object"), "properties": .object(properties),
                                    "required": .array(spec.params.filter(\.required).map { .string($0.name) })]),
            "annotations": .object(["readOnlyHint": .bool(spec.effect == .readOnly),
                                    "destructiveHint": .bool(spec.effect == .externalSideEffect),
                                    "openWorldHint": .bool(spec.effect == .externalSideEffect)]),
        ])
    }

    private func absolute(_ path: String) -> String {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true)).standardizedFileURL.path
    }

    /// A result as the agent reads it: plain text as is, anything else as JSON.
    static func text(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .null: return "done"
        default:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    private func encode(_ message: [String: JSONValue]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]  // one line: no pretty printing
        return (try? encoder.encode(JSONValue.object(message))) ?? Data()
    }
}
