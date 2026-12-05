import Foundation

/// A path or word made safe to type into a shell: left as is when it has nothing the shell
/// would interpret, otherwise wrapped in single quotes.
public func shellQuoted(_ text: String) -> String {
    let safe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+:@%,=")
    if !text.isEmpty, text.allSatisfy(safe.contains) { return text }
    return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
}

/// The line `krm agent` types into a new terminal pane (KRAMA_SPEC.md Phase 4 item 3): the
/// agent started with Krama's MCP server added for this session only (`--mcp-config` takes
/// the JSON itself, so no config file is written), in `folder`, with an opening prompt.
///
/// Antigravity's `agy` has no per-session MCP flag (checked: `agy --help`, 2026-11-15), so it
/// gets Krama's tools only once connected in Settings › Agents (`MCPClientTarget`).
public func agentCommand(_ agent: String, krm: String, prompt: String?, folder: String?) throws -> String {
    var line: String
    switch agent {
    case "claude":
        let server: [String: Any] = ["mcpServers": ["krama": ["command": krm, "args": ["mcp-stdio"]]]]
        let json = try JSONSerialization.data(withJSONObject: server, options: [.sortedKeys, .withoutEscapingSlashes])
        line = "claude --mcp-config " + shellQuoted(String(decoding: json, as: UTF8.self))
        if let prompt, !prompt.isEmpty { line += " " + shellQuoted(prompt) }
    case "antigravity":
        line = "agy"
        if let prompt, !prompt.isEmpty { line += " -i " + shellQuoted(prompt) }
    case "gemini":
        line = "gemini"
        if let prompt, !prompt.isEmpty { line += " -i " + shellQuoted(prompt) }
    default:
        throw AgentError(message: "krm agent knows claude, gemini and antigravity. For another agent app, add an MCP server in its settings with the command: \(krm) mcp-stdio")
    }
    if let folder, !folder.isEmpty { line = "cd " + shellQuoted(folder) + " && " + line }
    return line
}

/// Expand `@sel` and `@<node>` tokens in an agent prompt by appending a `[Krama Context]`
/// block with each referenced node's summary from `describe(nodeName)`.
public func expandAgentReferences(_ prompt: String, selected: String?, describe: (String) -> String?) -> String {
    guard prompt.contains("@") else { return prompt }
    var rewritten = prompt
    if let selected, !selected.isEmpty {
        rewritten = rewritten.replacingOccurrences(of: "@sel", with: "@\(selected)")
    }
    var seen: Set<String> = []
    var notes: [String] = []
    let chars = Array(rewritten)
    var i = 0
    while i < chars.count {
        if chars[i] == "@" {
            var j = i + 1
            while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "-" || chars[j] == "." || chars[j] == ":" {
                j += 1
            }
            if j > i + 1 {
                let token = String(chars[(i + 1)..<j])
                let lookup = (token == "board" || token == "vault") ? "\(token):all" : token
                if !seen.contains(token), let info = describe(lookup) {
                    seen.insert(token)
                    notes.append("@\(token): \(info)")
                }
            }
            i = j
        } else {
            i += 1
        }
    }
    guard !notes.isEmpty else { return rewritten }
    return rewritten + "\n\n[Krama Context]\n" + notes.joined(separator: "\n")
}

public struct AgentError: Error { public let message: String }

/// MCP client target configurable from **Settings › Agents** (Claude Desktop, Claude Code, Antigravity).
public struct MCPClientTarget: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    /// Relative path from the user's home folder (`~`).
    public let configFile: String
    /// Optional native CLI program (e.g. `claude`) that safely owns & locks `configFile` so Krama
    /// never hand-rewrites an active config file while the client is running.
    public let cliProgram: String?
    public let cliRemoveArgs: [String]
    public let cliAddArgs: [String]

    public static let all: [MCPClientTarget] = [
        MCPClientTarget(
            id: "claude_desktop",
            title: "Claude Desktop",
            configFile: "Library/Application Support/Claude/claude_desktop_config.json",
            cliProgram: nil,
            cliRemoveArgs: [],
            cliAddArgs: []
        ),
        MCPClientTarget(
            id: "claude_code",
            title: "Claude Code",
            configFile: ".claude.json",
            cliProgram: "claude",
            cliRemoveArgs: ["mcp", "remove", "krama", "-s", "user"],
            cliAddArgs: ["mcp", "add", "-s", "user", "krama", "--"]
        ),
        MCPClientTarget(
            id: "antigravity",
            title: "Antigravity",
            configFile: ".gemini/config/mcp_config.json",
            cliProgram: nil,
            cliRemoveArgs: [],
            cliAddArgs: []
        ),
    ]

    public static func find(_ id: String) -> MCPClientTarget {
        all.first(where: { $0.id == id }) ?? all[1]
    }

    public func resolvedPath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent(configFile)
    }

    /// Shell command that delegates MCP registration to the client's own CLI (when available) so
    /// Krama never races a running client writing to its own state/config file.
    public func cliUpdateCommand(krmPath: String) -> String? {
        guard let cliProgram, !cliProgram.isEmpty else { return nil }
        let removeCmd = ([cliProgram] + cliRemoveArgs).map(shellQuoted).joined(separator: " ")
        let addCmd = ([cliProgram] + cliAddArgs + [krmPath, "mcp-stdio"]).map(shellQuoted).joined(separator: " ")
        return "\(removeCmd) >/dev/null 2>&1 || true; \(addCmd)"
    }

    /// True when the client's JSON config already defines a top-level `mcpServers.krama` entry.
    public func isConfigured(configData: Data?) -> Bool {
        guard let configData,
              let top = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
              let servers = top["mcpServers"] as? [String: Any] else { return false }
        return servers["krama"] != nil
    }

    /// Returns a pretty-printed JSON config with `mcpServers.krama` merged cleanly while preserving
    /// every other key and MCP server in `existingData`.
    public func mergedConfigJSON(existingData: Data?, krmPath: String) throws -> Data {
        var top: [String: Any] = [:]
        if let existingData, !existingData.isEmpty {
            let trimmed = String(decoding: existingData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
                    throw AgentError(message: "Existing config file is not a JSON object.")
                }
                top = parsed
            }
        }
        var servers = (top["mcpServers"] as? [String: Any]) ?? [:]
        servers["krama"] = [
            "command": krmPath,
            "args": ["mcp-stdio"],
        ]
        top["mcpServers"] = servers
        let data = try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data + Data("\n".utf8)
    }

    /// Minimal Krama MCP snippet shown in Settings › Agents preview.
    public static func snippetJSON(krmPath: String) -> String {
        let obj: [String: Any] = [
            "mcpServers": [
                "krama": [
                    "command": krmPath,
                    "args": ["mcp-stdio"],
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
