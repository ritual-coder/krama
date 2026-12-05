import Foundation
import Testing
@testable import KramaCore

@Test func pathsAreQuotedOnlyWhenNeeded() {
    #expect(shellQuoted("/Users/me/clip.mov") == "/Users/me/clip.mov")
    #expect(shellQuoted("/Users/me/My Song.mp3") == "'/Users/me/My Song.mp3'")
    #expect(shellQuoted("/tmp/it's.png") == #"'/tmp/it'\''s.png'"#)
    #expect(shellQuoted("a$(rm -rf x).png") == "'a$(rm -rf x).png'")  // nothing runs when pasted
    #expect(shellQuoted("") == "''")
}

@Test func agentLineCarriesKramasServerAndThePrompt() throws {
    let line = try agentCommand("claude", krm: "/Apps/My Tools/krm", prompt: "make it pulse, don't stop", folder: "/work/my show")
    #expect(line.hasPrefix("cd '/work/my show' && claude --mcp-config '"))
    #expect(line.contains(#"{"mcpServers":{"krama":{"args":["mcp-stdio"],"command":"/Apps/My Tools/krm"}}}"#))
    #expect(line.hasSuffix(#" 'make it pulse, don'\''t stop'"#))  // the apostrophe survives the shell
    #expect(try agentCommand("claude", krm: "/k", prompt: nil, folder: nil) == #"claude --mcp-config '{"mcpServers":{"krama":{"args":["mcp-stdio"],"command":"/k"}}}'"#)
    #expect(try agentCommand("antigravity", krm: "/k", prompt: "hi there", folder: nil) == "agy -i 'hi there'")
    #expect(try agentCommand("gemini", krm: "/k", prompt: "hi there", folder: nil) == "gemini -i 'hi there'")
    #expect(throws: AgentError.self) { try agentCommand("unknown", krm: "/k", prompt: nil, folder: nil) }
}

@Test func expandAgentReferencesResolvesSelAndNamedNodes() {
    let out = expandAgentReferences("Pulse @sel toward @audio.wav", selected: "ripple.fs") { name in
        if name == "ripple.fs" { return "kind=shader, file=/tmp/ripple.fs" }
        if name == "audio.wav" { return "kind=audio, file=/tmp/audio.wav" }
        return nil
    }
    #expect(out.hasPrefix("Pulse @ripple.fs toward @audio.wav"))
    #expect(out.contains("[Krama Context]"))
    #expect(out.contains("@ripple.fs: kind=shader, file=/tmp/ripple.fs"))
    #expect(out.contains("@audio.wav: kind=audio, file=/tmp/audio.wav"))
}

@Test func mcpClientTargetsMergeConfigAndRoundTripConfigFlags() throws {
    #expect(MCPClientTarget.all.map(\.id) == ["claude_desktop", "claude_code", "antigravity"])
    let desktop = MCPClientTarget.find("claude_desktop")
    #expect(desktop.title == "Claude Desktop")
    #expect(desktop.configFile == "Library/Application Support/Claude/claude_desktop_config.json")

    // Merges krama into existing JSON without clobbering other servers or top-level keys
    let existing = Data(#"{"theme":"dark","mcpServers":{"other":{"command":"/usr/bin/other","args":[]}}}"#.utf8)
    #expect(!desktop.isConfigured(configData: existing))
    let merged = try desktop.mergedConfigJSON(existingData: existing, krmPath: "/Apps/krama/krm")
    #expect(desktop.isConfigured(configData: merged))
    let obj = try #require(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
    #expect(obj["theme"] as? String == "dark")
    let servers = try #require(obj["mcpServers"] as? [String: Any])
    #expect(servers["other"] != nil)
    let kramaEntry = try #require(servers["krama"] as? [String: Any])
    #expect(kramaEntry["command"] as? String == "/Apps/krama/krm")
    #expect(kramaEntry["args"] as? [String] == ["mcp-stdio"])

    // Config roundtrip for mcp_server & mcp_client
    var cfg = KramaConfig()
    cfg.mcpServerEnabled = false
    cfg.mcpClient = "antigravity"
    let parsed = try KramaConfig(toml: cfg.tomlText)
    #expect(parsed.mcpServerEnabled == false)
    #expect(parsed.mcpClient == "antigravity")

    // Claude Code delegates config updates to its own CLI so Krama never races ~/.claude.json
    let ccCmd = try #require(MCPClientTarget.find("claude_code").cliUpdateCommand(krmPath: "/tmp/my build/krm"))
    #expect(ccCmd.contains("claude mcp remove krama -s user"))
    #expect(ccCmd.contains("claude mcp add -s user krama -- '/tmp/my build/krm' mcp-stdio"))
    #expect(MCPClientTarget.find("claude_desktop").cliUpdateCommand(krmPath: "/tmp/krm") == nil)
}
