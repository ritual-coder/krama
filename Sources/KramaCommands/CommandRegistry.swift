import Foundation

/// Any JSON value. Commands take and return these, so one definition serves the CLI,
/// the command bar and (later) MCP.
public enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var numberValue: Double? { if case .number(let n) = self { return n }; return nil }
}

/// What a command may change. Agents will need approval for `externalSideEffect`
/// (KRAMA_SPEC.md section 9.6).
public enum CommandEffect: String, Sendable, Codable {
    case readOnly, editsGraph, externalSideEffect
}

public struct CommandParam: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case string, number, bool
        /// A file path. Clients make it absolute before sending, because the app's working
        /// directory is not the caller's.
        case path
    }
    public var name: String
    public var kind: Kind
    public var required: Bool
    public var summary: String

    public init(_ name: String, _ kind: Kind, required: Bool = true, _ summary: String) {
        self.name = name; self.kind = kind; self.required = required; self.summary = summary
    }
}

/// One command, described once (KRAMA_SPEC.md section 6.1).
public struct CommandSpec: Sendable, Equatable, Codable {
    public var name: String
    public var summary: String
    public var params: [CommandParam]
    public var effect: CommandEffect

    public init(_ name: String, _ summary: String, params: [CommandParam] = [], effect: CommandEffect) {
        self.name = name; self.summary = summary; self.params = params; self.effect = effect
    }
}

public struct CommandError: Error, Equatable {
    public var code: Int
    public var message: String
    public init(_ message: String, code: Int = CommandError.failed) { self.message = message; self.code = code }

    // JSON-RPC 2.0 codes, plus one for "the command ran and refused".
    public static let parseError = -32700, invalidRequest = -32600, unknownCommand = -32601, invalidParams = -32602
    public static let failed = -32000
}

/// Every action the app offers. Synchronous commands run on the main actor (graph edits);
/// slow network/disk commands register via `registerAsync` so they execute off the main thread
/// without blocking rendering or show outputs.
@MainActor
public final class CommandRegistry {
    public typealias Handler = @MainActor ([String: JSONValue]) throws -> JSONValue
    public typealias AsyncHandler = @Sendable ([String: JSONValue]) async throws -> JSONValue
    private var commands: [String: (spec: CommandSpec, handler: Handler)] = [:]
    private var asyncCommands: [String: (spec: CommandSpec, handler: AsyncHandler)] = [:]
    /// When false, commands marked `.externalSideEffect` are refused.
    public var allowExternal = true
    /// When false, requests tagged as MCP (`mcp: true`) are refused while local terminal CLI stays active.
    public var mcpEnabled = true
    /// When true, only commands listed in `showModeAllowList` may run (`KRAMA_SPEC.md` §12.5).
    public var showModeLocked = false
    public var showModeAllowList: Set<String> = []

    public init() {
        // Built in: lets a client discover everything else, with parameter order and kinds.
        register(CommandSpec("commands", "List every command with its parameters", effect: .readOnly)) { [unowned self] _ in
            let data = try JSONEncoder().encode(self.specs)
            return try JSONDecoder().decode(JSONValue.self, from: data)
        }
    }

    public var specs: [CommandSpec] {
        (commands.values.map(\.spec) + asyncCommands.values.map(\.spec)).sorted { $0.name < $1.name }
    }

    public func register(_ spec: CommandSpec, handler: @escaping Handler) {
        asyncCommands.removeValue(forKey: spec.name)
        commands[spec.name] = (spec, handler)
    }

    /// Registers a command whose handler runs off the main thread via `handleAsync` (for MCP,
    /// bridges, OpenAPI, OSCQuery, and heavy background I/O).
    public func registerAsync(_ spec: CommandSpec, handler: @escaping AsyncHandler) {
        commands.removeValue(forKey: spec.name)
        asyncCommands[spec.name] = (spec, handler)
    }

    /// Removes a single dynamically registered command (e.g. when an MCP server or bridge disconnects).
    public func unregister(_ name: String) {
        commands.removeValue(forKey: name)
        asyncCommands.removeValue(forKey: name)
    }

    /// Removes all dynamically registered commands matching `prefix` (e.g. `"td."`).
    public func unregister(prefix: String) {
        for key in commands.keys where key.hasPrefix(prefix) {
            commands.removeValue(forKey: key)
        }
        for key in asyncCommands.keys where key.hasPrefix(prefix) {
            asyncCommands.removeValue(forKey: key)
        }
    }

    private func validate(_ spec: CommandSpec, name: String, arguments: [String: JSONValue]) throws {
        if showModeLocked && !showModeAllowList.contains(name) {
            throw CommandError("\(name): blocked while Show Mode is active")
        }
        if spec.effect == .externalSideEffect && !allowExternal {
            throw CommandError("\(name): external side-effect commands are disabled in Settings › Agents")
        }
        for param in spec.params {
            guard let value = arguments[param.name] else {
                if param.required { throw CommandError("\(name): missing '\(param.name)'", code: CommandError.invalidParams) }
                continue
            }
            let ok: Bool
            switch (param.kind, value) {
            case (.string, .string), (.path, .string), (.number, .number), (.bool, .bool): ok = true
            default: ok = false
            }
            guard ok else { throw CommandError("\(name): '\(param.name)' must be a \(param.kind.rawValue)", code: CommandError.invalidParams) }
        }
        if let extra = arguments.keys.first(where: { key in !spec.params.contains { $0.name == key } }) {
            throw CommandError("\(name): unknown parameter '\(extra)'", code: CommandError.invalidParams)
        }
    }

    /// Check the arguments against the command's description, then run a synchronous command.
    public func call(_ name: String, _ arguments: [String: JSONValue] = [:]) throws -> JSONValue {
        guard let command = commands[name] else {
            if asyncCommands[name] != nil {
                throw CommandError("'\(name)' is an async command; invoke via callAsync or handleAsync", code: CommandError.failed)
            }
            throw CommandError("unknown command '\(name)'", code: CommandError.unknownCommand)
        }
        try validate(command.spec, name: name, arguments: arguments)
        return try command.handler(arguments)
    }

    /// Check arguments on the main actor, then execute either a sync or off-main async command.
    public func callAsync(_ name: String, _ arguments: [String: JSONValue] = [:]) async throws -> JSONValue {
        if let command = commands[name] {
            try validate(command.spec, name: name, arguments: arguments)
            return try command.handler(arguments)
        }
        guard let asyncCmd = asyncCommands[name] else {
            throw CommandError("unknown command '\(name)'", code: CommandError.unknownCommand)
        }
        try validate(asyncCmd.spec, name: name, arguments: arguments)
        let handler = asyncCmd.handler
        return try await Task.detached(priority: .userInitiated) {
            try await handler(arguments)
        }.value
    }

    private struct Request: Decodable {
        var jsonrpc: String
        var id: JSONValue?
        var method: String
        var params: [String: JSONValue]?
        var mcp: Bool?
    }
    private struct Response: Encodable, Sendable {
        struct Failure: Encodable, Sendable { var code: Int; var message: String }
        var jsonrpc = "2.0"
        var id: JSONValue
        var result: JSONValue?
        var error: Failure?
    }

    private nonisolated static func encodeResponse(_ response: Response) -> Data {
        (try? JSONEncoder().encode(response)) ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"encoding failed"}}"#.utf8)
    }

    /// One JSON-RPC 2.0 request in, one response out (synchronous commands).
    public func handle(_ request: Data) -> Data {
        var response: Response
        do {
            let r: Request
            do { r = try JSONDecoder().decode(Request.self, from: request) } catch {
                throw CommandError("not a JSON-RPC request", code: CommandError.parseError)
            }
            guard r.jsonrpc == "2.0" else { throw CommandError("jsonrpc must be \"2.0\"", code: CommandError.invalidRequest) }
            response = Response(id: r.id ?? .null)
            if r.mcp == true && !mcpEnabled {
                response.error = .init(code: CommandError.failed, message: "MCP server is disabled in Krama (enable it in Settings › Agents)")
            } else {
                do { response.result = try call(r.method, r.params ?? [:]) } catch let e as CommandError {
                    response.error = .init(code: e.code, message: e.message)
                } catch {
                    response.error = .init(code: CommandError.failed, message: "\(error)")
                }
            }
        } catch let e as CommandError {
            response = Response(id: .null, error: .init(code: e.code, message: e.message))
        } catch {
            response = Response(id: .null, error: .init(code: CommandError.failed, message: "\(error)"))
        }
        return Self.encodeResponse(response)
    }

    /// Handles any JSON-RPC 2.0 request: synchronous commands answer immediately on the main actor,
    /// while `registerAsync` commands run off the main thread and invoke `completion` once finished.
    public func handleAsync(_ request: Data, completion: @escaping @Sendable (Data) -> Void) {
        let r: Request
        do {
            r = try JSONDecoder().decode(Request.self, from: request)
        } catch {
            completion(Self.encodeResponse(Response(id: .null, error: .init(code: CommandError.parseError, message: "not a JSON-RPC request"))))
            return
        }
        guard r.jsonrpc == "2.0" else {
            completion(Self.encodeResponse(Response(id: .null, error: .init(code: CommandError.invalidRequest, message: "jsonrpc must be \"2.0\""))))
            return
        }
        let id = r.id ?? .null
        if r.mcp == true && !mcpEnabled {
            completion(Self.encodeResponse(Response(id: id, error: .init(code: CommandError.failed, message: "MCP server is disabled in Krama (enable it in Settings › Agents)"))))
            return
        }
        let args = r.params ?? [:]

        // Off-main async command path
        if let asyncCmd = asyncCommands[r.method] {
            do {
                try validate(asyncCmd.spec, name: r.method, arguments: args)
            } catch let e as CommandError {
                completion(Self.encodeResponse(Response(id: id, error: .init(code: e.code, message: e.message))))
                return
            } catch {
                completion(Self.encodeResponse(Response(id: id, error: .init(code: CommandError.failed, message: "\(error)"))))
                return
            }
            let handler = asyncCmd.handler
            Task.detached(priority: .userInitiated) {
                var resp = Response(id: id)
                do {
                    resp.result = try await handler(args)
                } catch let e as CommandError {
                    resp.error = .init(code: e.code, message: e.message)
                } catch {
                    resp.error = .init(code: CommandError.failed, message: "\(error)")
                }
                completion(Self.encodeResponse(resp))
            }
            return
        }

        // Fast synchronous command path on MainActor
        var resp = Response(id: id)
        do {
            resp.result = try call(r.method, args)
        } catch let e as CommandError {
            resp.error = .init(code: e.code, message: e.message)
        } catch {
            resp.error = .init(code: CommandError.failed, message: "\(error)")
        }
        completion(Self.encodeResponse(resp))
    }
}
