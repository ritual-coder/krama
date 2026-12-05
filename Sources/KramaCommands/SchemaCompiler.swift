import Foundation

/// Phase 10 Schema Compiler (`KRAMA_SPEC.md` §10):
/// Translates external protocol schemas (`MCP tools/list`, `OSCQuery` JSON trees, and `OpenAPI` 3.x / Swagger 2.0)
/// into unified `CompiledDescriptor` records that drive CLI commands, completion, Inspector controls,
/// Bus addresses, and Agent tools — with one translator per protocol and zero per-app bridge code.
public enum SchemaProtocol: String, Sendable, Codable, Equatable {
    case mcp
    case oscQuery
    case openAPI
}

/// Value type metadata carried by a compiled descriptor for Bus & Inspector mapping.
public enum CompiledValueKind: String, Sendable, Codable, Equatable {
    case number
    case bool
    case string
    case choice
    case trigger
}

/// One unified descriptor compiled from an external schema endpoint.
public struct CompiledDescriptor: Sendable, Codable, Equatable {
    /// Namespace prefix (e.g. `"td"`, `"blender"`, `"unreal"`).
    public var namespace: String
    /// Original remote identifier (MCP tool name, OSC full path, or OpenAPI operationId/path).
    public var remoteName: String
    /// Generated Krama command name (e.g. `"td.ls"`, `"unreal.set_exposure"`).
    public var commandName: String
    /// Generated Krama Bus address (e.g. `"/bridge/td/ls"` or `"/osc/td/fader1"`).
    public var busAddress: String
    /// Human-readable description shown in CLI help, Inspector, and agent tool schemas.
    public var summary: String
    /// Compiled `CommandSpec` ready for direct registration in `CommandRegistry`.
    public var commandSpec: CommandSpec
    /// Primary value kind (used when mapped as a live Bus parameter / Inspector control).
    public var valueKind: CompiledValueKind
    /// Optional numeric min/max bounds for sliders and Bus normalization.
    public var rangeMin: Double?
    public var rangeMax: Double?
    /// Optional discrete choices (enum / OSCQuery `VALS`).
    public var choices: [String]?
    /// Source protocol format.
    public var sourceProtocol: SchemaProtocol
    /// Protocol-specific routing metadata (e.g. HTTP method & path for OpenAPI, OSC type tag for OSCQuery).
    public var routing: [String: String]

    public init(
        namespace: String,
        remoteName: String,
        commandName: String,
        busAddress: String,
        summary: String,
        commandSpec: CommandSpec,
        valueKind: CompiledValueKind = .string,
        rangeMin: Double? = nil,
        rangeMax: Double? = nil,
        choices: [String]? = nil,
        sourceProtocol: SchemaProtocol,
        routing: [String: String] = [:]
    ) {
        self.namespace = namespace
        self.remoteName = remoteName
        self.commandName = commandName
        self.busAddress = busAddress
        self.summary = summary
        self.commandSpec = commandSpec
        self.valueKind = valueKind
        self.rangeMin = rangeMin
        self.rangeMax = rangeMax
        self.choices = choices
        self.sourceProtocol = sourceProtocol
        self.routing = routing
    }
}

public enum SchemaCompiler {
    /// Sanitizes an arbitrary identifier into a clean lowercase command token (`a-z0-9_-`).
    public static func sanitizeToken(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevSep = false
        for ch in lower {
            if ch.isLetter || ch.isNumber || ch == "-" {
                out.append(ch)
                prevSep = false
            } else if ch == "_" || ch == "/" || ch == "." || ch == " " || ch == ":" {
                if !out.isEmpty && !prevSep {
                    out.append("_")
                    prevSep = true
                }
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out.isEmpty ? "item" : out
    }

    // MARK: - 1. MCP `tools/list` Translator

    /// Compiles an MCP `tools/list` response (`{"tools": [...]}` or raw `[...]`) into Krama descriptors.
    public static func compileMCPTools(namespace rawNamespace: String, payload: JSONValue) -> [CompiledDescriptor] {
        let ns = sanitizeToken(rawNamespace)
        let toolsArray: [JSONValue]
        if case .object(let obj) = payload, case .array(let arr)? = obj["tools"] {
            toolsArray = arr
        } else if case .array(let arr) = payload {
            toolsArray = arr
        } else {
            return []
        }

        var descriptors: [CompiledDescriptor] = []
        var usedCommandNames: Set<String> = []

        for entry in toolsArray {
            guard case .object(let tool) = entry,
                  let remoteName = tool["name"]?.stringValue,
                  !remoteName.isEmpty else { continue }
            let summary = tool["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "MCP tool '\(remoteName)'"

            // Parse annotations -> CommandEffect
            var effect: CommandEffect = .externalSideEffect
            if case .object(let ann)? = tool["annotations"] {
                if case .bool(true)? = ann["readOnlyHint"] {
                    effect = .readOnly
                } else if case .bool(false)? = ann["destructiveHint"],
                          case .bool(false)? = ann["openWorldHint"] {
                    effect = .editsGraph
                }
            }

            // Parse JSON Schema inputSchema
            var params: [CommandParam] = []
            var primaryKind: CompiledValueKind = .trigger
            var rangeMin: Double?
            var rangeMax: Double?
            var choices: [String]?

            if case .object(let schema)? = tool["inputSchema"] {
                var requiredSet: Set<String> = []
                if case .array(let reqs)? = schema["required"] {
                    for r in reqs {
                        if let s = r.stringValue { requiredSet.insert(s) }
                    }
                }
                if case .object(let props)? = schema["properties"] {
                    let orderedKeys = props.keys.sorted { a, b in
                        let ra = requiredSet.contains(a), rb = requiredSet.contains(b)
                        if ra != rb { return ra && !rb }
                        return a < b
                    }
                    for propName in orderedKeys {
                        guard case .object(let prop)? = props[propName] else { continue }
                        let jsonType = prop["type"]?.stringValue ?? "string"
                        let desc = prop["description"]?.stringValue ?? propName
                        let isRequired = requiredSet.contains(propName)

                        let kind: CommandParam.Kind
                        switch jsonType {
                        case "number", "integer":
                            kind = .number
                            if primaryKind == .trigger {
                                primaryKind = .number
                                rangeMin = prop["minimum"]?.numberValue
                                rangeMax = prop["maximum"]?.numberValue
                            }
                        case "boolean":
                            kind = .bool
                            if primaryKind == .trigger { primaryKind = .bool }
                        default:
                            if propName.lowercased().contains("path") || propName.lowercased().contains("file") {
                                kind = .path
                            } else {
                                kind = .string
                            }
                            if primaryKind == .trigger {
                                if case .array(let enumVals)? = prop["enum"] {
                                    let strs = enumVals.compactMap(\.stringValue)
                                    if !strs.isEmpty {
                                        primaryKind = .choice
                                        choices = strs
                                    } else {
                                        primaryKind = .string
                                    }
                                } else {
                                    primaryKind = .string
                                }
                            }
                        }
                        params.append(CommandParam(propName, kind, required: isRequired, desc))
                    }
                }
            }
            // Required parameters first so positional `krm` invocations work naturally.
            params.sort { lhs, rhs in
                if lhs.required != rhs.required { return lhs.required && !rhs.required }
                return lhs.name < rhs.name
            }

            let baseToken = sanitizeToken(remoteName)
            var cmdName = "\(ns).\(baseToken)"
            var suffix = 2
            while usedCommandNames.contains(cmdName) {
                cmdName = "\(ns).\(baseToken)_\(suffix)"
                suffix += 1
            }
            usedCommandNames.insert(cmdName)

            let spec = CommandSpec(cmdName, summary.isEmpty ? "MCP tool \(remoteName)" : summary, params: params, effect: effect)
            descriptors.append(CompiledDescriptor(
                namespace: ns,
                remoteName: remoteName,
                commandName: cmdName,
                busAddress: "/mcp/\(ns)/\(baseToken)",
                summary: spec.summary,
                commandSpec: spec,
                valueKind: primaryKind,
                rangeMin: rangeMin,
                rangeMax: rangeMax,
                choices: choices,
                sourceProtocol: .mcp,
                routing: ["server": ns, "tool": remoteName]
            ))
        }
        return descriptors
    }

    // MARK: - 2. OSCQuery JSON Tree Translator

    /// Compiles an OSCQuery 1.0 JSON root tree into Krama descriptors + `/osc/<ns>/...` bus targets.
    public static func compileOSCQueryTree(namespace rawNamespace: String, tree: JSONValue) -> [CompiledDescriptor] {
        let ns = sanitizeToken(rawNamespace)
        var descriptors: [CompiledDescriptor] = []
        var usedNames: Set<String> = []
        walkOSCQueryNode(tree, fallbackPath: "", namespace: ns, into: &descriptors, usedNames: &usedNames)
        return descriptors
    }

    private static func walkOSCQueryNode(
        _ node: JSONValue,
        fallbackPath: String,
        namespace ns: String,
        into out: inout [CompiledDescriptor],
        usedNames: inout Set<String>
    ) {
        guard case .object(let obj) = node else { return }
        let fullPath = obj["FULL_PATH"]?.stringValue ?? fallbackPath

        if let typeTag = obj["TYPE"]?.stringValue, !typeTag.isEmpty, !fullPath.isEmpty, fullPath != "/" {
            let desc = obj["DESCRIPTION"]?.stringValue ?? "OSCQuery parameter \(fullPath)"
            let access = obj["ACCESS"]?.numberValue.flatMap(Int.init(exactly:)) ?? 3
            let isWritable = (access == 2 || access == 3)
            let isReadable = (access == 1 || access == 3)

            var rMin: Double?
            var rMax: Double?
            var choices: [String]?
            if case .array(let ranges)? = obj["RANGE"], let first = ranges.first, case .object(let rObj) = first {
                rMin = rObj["MIN"]?.numberValue
                rMax = rObj["MAX"]?.numberValue
                if case .array(let vals)? = rObj["VALS"] {
                    let strs = vals.compactMap(\.stringValue)
                    if !strs.isEmpty { choices = strs }
                }
            }

            let primaryTag = typeTag.first ?? "f"
            let valueKind: CompiledValueKind
            let paramKind: CommandParam.Kind
            switch primaryTag {
            case "f", "i", "d", "h":
                valueKind = .number
                paramKind = .number
            case "T", "F":
                valueKind = .bool
                paramKind = .bool
            case "s", "S":
                valueKind = (choices != nil) ? .choice : .string
                paramKind = .string
            case "N", "I":
                valueKind = .trigger
                paramKind = .bool
            default:
                valueKind = .number
                paramKind = .number
            }

            let trimmed = fullPath.hasPrefix("/") ? String(fullPath.dropFirst()) : fullPath
            let token = sanitizeToken(trimmed)
            var cmdName = "\(ns).\(token)"
            var suffix = 2
            while usedNames.contains(cmdName) {
                cmdName = "\(ns).\(token)_\(suffix)"
                suffix += 1
            }
            usedNames.insert(cmdName)

            var params: [CommandParam] = []
            if isWritable && valueKind != .trigger {
                let rangeNote: String
                if let lo = rMin, let hi = rMax {
                    rangeNote = "value (\(lo)...\(hi))"
                } else {
                    rangeNote = "value to send to \(fullPath)"
                }
                params.append(CommandParam("value", paramKind, required: !isReadable, rangeNote))
            }

            let effect: CommandEffect = isWritable ? .externalSideEffect : .readOnly
            let spec = CommandSpec(cmdName, desc, params: params, effect: effect)
            out.append(CompiledDescriptor(
                namespace: ns,
                remoteName: fullPath,
                commandName: cmdName,
                busAddress: "/osc/\(ns)/\(trimmed)",
                summary: desc,
                commandSpec: spec,
                valueKind: valueKind,
                rangeMin: rMin,
                rangeMax: rMax,
                choices: choices,
                sourceProtocol: .oscQuery,
                routing: [
                    "osc_path": fullPath,
                    "osc_type": typeTag,
                    "access": String(access),
                ]
            ))
        }

        if case .object(let contents)? = obj["CONTENTS"] {
            for key in contents.keys.sorted() {
                if let child = contents[key] {
                    let nextPath = (fullPath == "/" || fullPath.isEmpty) ? "/\(key)" : "\(fullPath)/\(key)"
                    walkOSCQueryNode(child, fallbackPath: nextPath, namespace: ns, into: &out, usedNames: &usedNames)
                }
            }
        }
    }

    // MARK: - 3. OpenAPI 3.x / Swagger 2.0 Translator

    /// Compiles an OpenAPI 3.x or Swagger 2.0 JSON document into Krama descriptors & CLI commands.
    public static func compileOpenAPI(namespace rawNamespace: String, document: JSONValue) -> [CompiledDescriptor] {
        let ns = sanitizeToken(rawNamespace)
        guard case .object(let root) = document,
              case .object(let paths)? = root["paths"] else {
            return []
        }

        // Extract base URL if present (`servers[0].url` in OpenAPI 3.x or `host` + `basePath` in Swagger 2.0)
        var baseURL = ""
        if case .array(let servers)? = root["servers"],
           case .object(let first)? = servers.first,
           let url = first["url"]?.stringValue {
            baseURL = url
        } else if let host = root["host"]?.stringValue {
            let basePath = root["basePath"]?.stringValue ?? ""
            baseURL = "http://\(host)\(basePath)"
        }

        let httpMethods = ["get", "post", "put", "patch", "delete"]
        var descriptors: [CompiledDescriptor] = []
        var usedNames: Set<String> = []

        for path in paths.keys.sorted() {
            guard case .object(let pathItem)? = paths[path] else { continue }
            for method in httpMethods {
                guard case .object(let op)? = pathItem[method] else { continue }
                let opID = op["operationId"]?.stringValue ?? "\(method)_\(path)"
                let summary = op["summary"]?.stringValue
                    ?? op["description"]?.stringValue
                    ?? "\(method.uppercased()) \(path)"

                var params: [CommandParam] = []
                var seenParams: Set<String> = []

                // Path & query parameters
                if case .array(let opParams)? = op["parameters"] {
                    for p in opParams {
                        guard case .object(let pObj) = p,
                              let pName = pObj["name"]?.stringValue,
                              !seenParams.contains(pName) else { continue }
                        let required = (pObj["required"] == .bool(true)) || (pObj["in"]?.stringValue == "path")
                        let pDesc = pObj["description"]?.stringValue ?? "\(pObj["in"]?.stringValue ?? "query") parameter \(pName)"
                        let schemaType: String = {
                            if case .object(let sch)? = pObj["schema"], let t = sch["type"]?.stringValue { return t }
                            return pObj["type"]?.stringValue ?? "string"
                        }()
                        let kind = commandParamKind(forOpenAPIType: schemaType)
                        params.append(CommandParam(pName, kind, required: required, pDesc))
                        seenParams.insert(pName)
                    }
                }

                // JSON requestBody properties (OpenAPI 3.x)
                var bodyKeys: [String] = []
                if case .object(let reqBody)? = op["requestBody"],
                   case .object(let content)? = reqBody["content"],
                   case .object(let appJSON)? = content["application/json"],
                   case .object(let schema)? = appJSON["schema"] {
                    var reqSet: Set<String> = []
                    if case .array(let reqs)? = schema["required"] {
                        for r in reqs { if let s = r.stringValue { reqSet.insert(s) } }
                    }
                    if case .object(let props)? = schema["properties"] {
                        for propName in props.keys.sorted() where !seenParams.contains(propName) {
                            guard case .object(let prop)? = props[propName] else { continue }
                            let pType = prop["type"]?.stringValue ?? "string"
                            let pDesc = prop["description"]?.stringValue ?? propName
                            params.append(CommandParam(propName, commandParamKind(forOpenAPIType: pType), required: reqSet.contains(propName), pDesc))
                            seenParams.insert(propName)
                            bodyKeys.append(propName)
                        }
                    }
                }

                params.sort { lhs, rhs in
                    if lhs.required != rhs.required { return lhs.required && !rhs.required }
                    return lhs.name < rhs.name
                }

                let token = sanitizeToken(opID)
                var cmdName = "\(ns).\(token)"
                var suffix = 2
                while usedNames.contains(cmdName) {
                    cmdName = "\(ns).\(token)_\(suffix)"
                    suffix += 1
                }
                usedNames.insert(cmdName)

                let effect: CommandEffect = (method == "get") ? .readOnly : .externalSideEffect
                let spec = CommandSpec(cmdName, summary, params: params, effect: effect)
                var routing: [String: String] = [
                    "method": method.uppercased(),
                    "path": path,
                ]
                if !baseURL.isEmpty { routing["base_url"] = baseURL }
                if !bodyKeys.isEmpty { routing["body_keys"] = bodyKeys.joined(separator: ",") }

                descriptors.append(CompiledDescriptor(
                    namespace: ns,
                    remoteName: opID,
                    commandName: cmdName,
                    busAddress: "/api/\(ns)/\(token)",
                    summary: summary,
                    commandSpec: spec,
                    valueKind: params.first?.kind == .number ? .number : (params.first?.kind == .bool ? .bool : .string),
                    sourceProtocol: .openAPI,
                    routing: routing
                ))
            }
        }
        return descriptors
    }

    private static func commandParamKind(forOpenAPIType type: String) -> CommandParam.Kind {
        switch type {
        case "number", "integer": return .number
        case "boolean": return .bool
        default: return .string
        }
    }
}
