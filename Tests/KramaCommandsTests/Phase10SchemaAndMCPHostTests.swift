import Darwin
import Foundation
import Testing
@testable import KramaCommands

private func isRunningOffMainThread() -> Bool { !Thread.isMainThread }

@Test func schemaCompilerTranslatesMCPOSCQueryAndOpenAPI() throws {
    // 1. MCP tools/list -> CommandSpec + Bus address
    let mcpJSON = """
    {
      "tools": [
        {
          "name": "set_exposure",
          "description": "Set scene camera exposure",
          "annotations": {"readOnlyHint": false, "destructiveHint": false, "openWorldHint": false},
          "inputSchema": {
            "type": "object",
            "properties": {
              "value": {"type": "number", "minimum": -4, "maximum": 4, "description": "EV stops"},
              "camera": {"type": "string", "enum": ["main", "wide"], "description": "Camera name"}
            },
            "required": ["value"]
          }
        },
        {
          "name": "list_objects",
          "description": "List objects in scene",
          "annotations": {"readOnlyHint": true},
          "inputSchema": {"type": "object", "properties": {}}
        }
      ]
    }
    """
    let mcpPayload = try JSONDecoder().decode(JSONValue.self, from: Data(mcpJSON.utf8))
    let mcpDescs = SchemaCompiler.compileMCPTools(namespace: "Blender", payload: mcpPayload)
    #expect(mcpDescs.count == 2)
    #expect(mcpDescs[0].commandName == "blender.set_exposure")
    #expect(mcpDescs[0].busAddress == "/mcp/blender/set_exposure")
    #expect(mcpDescs[0].commandSpec.effect == .editsGraph)
    #expect(mcpDescs[0].commandSpec.params.first?.name == "value")
    #expect(mcpDescs[0].commandSpec.params.first?.required == true)
    #expect(mcpDescs[0].rangeMin == -4 && mcpDescs[0].rangeMax == 4)
    #expect(mcpDescs[1].commandSpec.effect == .readOnly)

    // 2. OSCQuery tree -> CommandSpec + /osc/<ns>/... bus targets
    let oscqJSON = """
    {
      "FULL_PATH": "/",
      "CONTENTS": {
        "project1": {
          "FULL_PATH": "/project1",
          "CONTENTS": {
            "fader1": {
              "FULL_PATH": "/project1/fader1",
              "TYPE": "f",
              "ACCESS": 3,
              "DESCRIPTION": "Master opacity fader",
              "RANGE": [{"MIN": 0.0, "MAX": 1.0}],
              "VALUE": [0.5]
            },
            "mode": {
              "FULL_PATH": "/project1/mode",
              "TYPE": "s",
              "ACCESS": 3,
              "RANGE": [{"VALS": ["Add", "Screen"]}],
              "VALUE": ["Add"]
            }
          }
        }
      }
    }
    """
    let oscqPayload = try JSONDecoder().decode(JSONValue.self, from: Data(oscqJSON.utf8))
    let oscqDescs = SchemaCompiler.compileOSCQueryTree(namespace: "td", tree: oscqPayload)
    #expect(oscqDescs.count == 2)
    let fader = try #require(oscqDescs.first(where: { $0.remoteName == "/project1/fader1" }))
    #expect(fader.commandName == "td.project1_fader1")
    #expect(fader.busAddress == "/osc/td/project1/fader1")
    #expect(fader.rangeMin == 0.0 && fader.rangeMax == 1.0)
    let mode = try #require(oscqDescs.first(where: { $0.remoteName == "/project1/mode" }))
    #expect(mode.choices == ["Add", "Screen"])

    // 3. OpenAPI 3.0 -> CommandSpec + HTTP routing metadata
    let openAPIJSON = """
    {
      "openapi": "3.0.3",
      "servers": [{"url": "http://127.0.0.1:30010"}],
      "paths": {
        "/remote/info": {
          "get": {
            "operationId": "getInfo",
            "summary": "Read Unreal Remote Control info"
          }
        },
        "/remote/object/property": {
          "put": {
            "operationId": "setProperty",
            "summary": "Update Unreal actor property",
            "requestBody": {
              "content": {
                "application/json": {
                  "schema": {
                    "type": "object",
                    "required": ["objectPath", "intensity"],
                    "properties": {
                      "objectPath": {"type": "string"},
                      "intensity": {"type": "number"}
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    """
    let openAPIDoc = try JSONDecoder().decode(JSONValue.self, from: Data(openAPIJSON.utf8))
    let openAPIDescs = SchemaCompiler.compileOpenAPI(namespace: "unreal", document: openAPIDoc)
    #expect(openAPIDescs.count == 2)
    let infoOp = try #require(openAPIDescs.first(where: { $0.commandName == "unreal.getinfo" }))
    #expect(infoOp.commandSpec.effect == .readOnly)
    #expect(infoOp.routing["method"] == "GET")
    let setOp = try #require(openAPIDescs.first(where: { $0.commandName == "unreal.setproperty" }))
    #expect(setOp.commandSpec.effect == .externalSideEffect)
    #expect(setOp.routing["base_url"] == "http://127.0.0.1:30010")
    #expect(setOp.commandSpec.params.count == 2)
}

@Test func hermeticRuntimeChecksumAndIsolationWork() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-rt-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let mgr = HermeticRuntimeManager(rootDirectory: tmp)
    let sample = tmp.appendingPathComponent("archive.tar.gz")
    let bytes = Data("krama-hermetic-runtime-payload".utf8)
    try bytes.write(to: sample)
    let expectedHash = HermeticRuntimeManager.sha256Hex(of: bytes)
    try HermeticRuntimeManager.verifyChecksum(file: sample, expectedSHA256: expectedHash)

    let manifest = "\(expectedHash)  uv-aarch64-apple-darwin.tar.gz\n"
    #expect(HermeticRuntimeManager.parseChecksum(named: "uv-aarch64-apple-darwin.tar.gz", fromManifest: manifest) == expectedHash)

    #expect(throws: HermeticRuntimeManager.RuntimeError.self) {
        try HermeticRuntimeManager.verifyChecksum(file: sample, expectedSHA256: String(repeating: "0", count: 64))
    }

    // Install a fake executable `uvx` into Krama's isolated bin dir and confirm resolution prefers it
    let uvBinDir = mgr.binDirectory(for: .uv)
    try FileManager.default.createDirectory(at: uvBinDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var walk = uvBinDir
    while walk.path.hasPrefix(tmp.path) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: walk.path)
        if walk.path == tmp.path { break }
        walk.deleteLastPathComponent()
    }
    let uvx = uvBinDir.appendingPathComponent("uvx")
    try Data("#!/bin/sh\necho ok\n".utf8).write(to: uvx)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uvx.path)
    #expect(mgr.resolveExecutable("uvx") == uvx.path)
    #expect(mgr.environment()["PATH"]?.hasPrefix(uvBinDir.path) == true)
}

@MainActor
@Test func mcpHostStdioEndToEndCompilesToolsIntoCommandRegistryAndBus() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-mcphost-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Create a minimal real MCP stdio server script (Python 3 stdlib) — also emits a hostile huge-id noise line before real response
    let serverScript = tmp.appendingPathComponent("mock_mcp.py")
    let py = """
    import json, sys
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        msg = json.loads(raw)
        if "id" not in msg:
            continue
        mid = msg["id"]
        method = msg.get("method")
        if method == "initialize":
            # Flood > 128 KB to stderr to prove FileHandle.nullDevice prevents 64 KB pipe-buffer deadlocks!
            sys.stderr.write("x" * 131072 + "\\n")
            sys.stderr.flush()
            # Emit a hostile out-of-range id noise frame first; client must ignore without trapping!
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": 1e20, "error": {"code": 1e20, "message": "noise"}}) + "\\n")
            res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock", "version": "1.0"}}
        elif method == "tools/list":
            res = {"tools": [
                {"name": "gain", "description": "Compute scaled gain", "annotations": {"readOnlyHint": True},
                 "inputSchema": {"type": "object", "properties": {"amount": {"type": "number", "minimum": 0, "maximum": 1}}, "required": ["amount"]}}
            ]}
        elif method == "tools/call":
            args = msg["params"].get("arguments", {})
            val = float(args.get("amount", 0.0)) * 2.0
            res = {"content": [{"type": "text", "text": str(val)}], "isError": False}
        else:
            res = {}
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": res}) + "\\n")
        sys.stdout.flush()
    """
    try py.write(to: serverScript, atomically: true, encoding: .utf8)

    let registry = CommandRegistry()
    let host = MCPHostManager(
        storeURL: tmp.appendingPathComponent("mcp-servers.json"),
        installRoot: tmp.appendingPathComponent("servers", isDirectory: true),
        runtimes: HermeticRuntimeManager(rootDirectory: tmp.appendingPathComponent("rt", isDirectory: true))
    )
    host.attach(registry: registry)

    let cfg = MCPServerConfig(
        name: "demo",
        transport: .stdio(command: "/usr/bin/python3", args: ["-u", serverScript.path], env: [:], cwd: tmp.path),
        source: "test"
    )
    _ = try host.add(cfg, autoConnect: false)
    let compiled = try await host.connectAsync(named: "demo")
    defer { host.disconnectAll() }

    #expect(host.isConnected(named: "demo"))
    #expect(compiled.count == 1)
    #expect(compiled[0].commandName == "demo.gain")
    #expect(registry.specs.contains(where: { $0.name == "demo.gain" }))

    // Invoke via off-main async CommandRegistry path AND concurrently (findings #2 & #5)
    async let callA = registry.callAsync("demo.gain", ["amount": .number(0.35)])
    async let callB = registry.callAsync("demo.gain", ["amount": .number(0.6)])
    let (outA, outB) = try await (callA, callB)
    if case .object(let objA) = outA, case .array(let contentA)? = objA["content"], case .object(let firstA)? = contentA.first,
       case .object(let objB) = outB, case .array(let contentB)? = objB["content"], case .object(let firstB)? = contentB.first {
        #expect(firstA["text"]?.stringValue == "0.7")
        #expect(firstB["text"]?.stringValue == "1.2")
    } else {
        Issue.record("unexpected concurrent MCP tool results: \(outA) / \(outB)")
    }
    #expect((host.busValues["/mcp/demo/gain"] ?? 0) > 0.6)

    // Verify hostile OSCQuery ACCESS = 1e20 does not trap and falls back to 3 (finding #3)
    let hostileOSCQ = try JSONDecoder().decode(JSONValue.self, from: Data("""
    {"FULL_PATH":"/","CONTENTS":{"x":{"FULL_PATH":"/x","TYPE":"f","ACCESS":1e20}}}
    """.utf8))
    let oscqDescs = SchemaCompiler.compileOSCQueryTree(namespace: "h", tree: hostileOSCQ)
    #expect(oscqDescs.first?.routing["access"] == "3")

    // Verify off-main execution inside handleAsync (finding #5)
    registry.registerAsync(CommandSpec("bg.check", "Runs off main thread", effect: .readOnly)) { _ in
        .bool(isRunningOffMainThread())
    }
    let offMain = try await registry.callAsync("bg.check", [:])
    #expect(offMain == .bool(true))

    // Disconnect removes the dynamically compiled command cleanly
    host.disconnect(named: "demo")
    #expect(!registry.specs.contains(where: { $0.name == "demo.gain" }))
}

@Test func mcpRegistryParserAndConfigImportExportWork() throws {
    let regJSON = """
    {
      "servers": [
        {
          "server": {
            "name": "io.github.example/blender-mcp",
            "description": "Control Blender scenes",
            "version": "1.2.0",
            "packages": [{"registryType": "pypi", "identifier": "blender-mcp"}]
          }
        }
      ]
    }
    """
    let entries = MCPRegistryClient.parseRegistryResponse(Data(regJSON.utf8))
    #expect(entries.count == 1)
    #expect(entries[0].packageIdentifier == "blender-mcp")

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-mcp-mig-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let cfgFromReg = MCPRegistryClient.makeServerConfig(from: entries[0], installRoot: tmp)
    if case .stdio(let cmd, let args, _, _) = cfgFromReg.transport {
        #expect(cmd == "uvx" && args == ["blender-mcp"])
    } else {
        Issue.record("expected stdio uvx config for pypi registry server")
    }

    // Import from a mock .claude.json (skipping self "krama")
    let claudeFile = tmp.appendingPathComponent(".claude.json")
    try """
    {
      "mcpServers": {
        "krama": {"command": "krm", "args": ["mcp-stdio"]},
        "figma": {"url": "http://127.0.0.1:3845/mcp"}
      }
    }
    """.write(to: claudeFile, atomically: true, encoding: .utf8)

    let imported = MCPConfigMigrator.importServers(from: [.init(clientName: "claude", url: claudeFile)])
    #expect(imported.count == 1)
    #expect(imported[0].name == "figma")

    // Export diff preview (confirm: false must NOT write)
    let geminiFile = tmp.appendingPathComponent("gemini-settings.json")
    let preview = try MCPConfigMigrator.exportServers([cfgFromReg], to: .init(clientName: "gemini", url: geminiFile), confirm: false)
    #expect(!preview.applied)
    #expect(preview.diff.contains("blender-mcp"))
    #expect(!FileManager.default.fileExists(atPath: geminiFile.path))

    // Export confirmed (confirm: true writes file)
    let applied = try MCPConfigMigrator.exportServers([cfgFromReg], to: .init(clientName: "gemini", url: geminiFile), confirm: true)
    #expect(applied.applied)
    #expect(FileManager.default.fileExists(atPath: geminiFile.path))
}

@Test func socketServerDropsStaleAsyncReplyWhenClientDisconnectsAndFDReused() throws {
    let sockPath = NSTemporaryDirectory() + "krama-gen-\(UUID().uuidString.prefix(8)).sock"
    defer { unlink(sockPath) }

    var verifiedExactFDReuse = false
    for _ in 0..<8 {
        let slowStarted = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        let staleFlushed = DispatchSemaphore(value: 0)

        let srvQueue = DispatchQueue(label: "krama.test.socket.gen")
        let server = SocketServer(path: sockPath, queue: srvQueue) { reqData, reply in
            let text = String(decoding: reqData, as: UTF8.self)
            if text == "slow" {
                DispatchQueue.global().async {
                    slowStarted.signal()
                    _ = releaseSlow.wait(timeout: .now() + 5)
                    reply(Data("STALE_CLIENT_1".utf8))
                    srvQueue.sync {}
                    staleFlushed.signal()
                }
            } else {
                DispatchQueue.global().async {
                    // Release Client 1's stale reply BEFORE answering Client 2 so any fd-reuse bug delivers STALE_CLIENT_1 first.
                    releaseSlow.signal()
                    _ = staleFlushed.wait(timeout: .now() + 5)
                    reply(Data("FRESH_CLIENT_2".utf8))
                }
            }
        }
        try server.start()
        defer { server.stop() }

        // Client 1: connect, send "slow\n", record its accepted server (fd, generation), then close immediately (simulating Ctrl-C)
        let conn1: (fd: Int32, generation: UInt64)
        do {
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: sockPath.utf8) }
            let fd1 = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            #expect(fd1 >= 0)
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd1, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            #expect(connected == 0)
            let payload = Data("slow\n".utf8)
            _ = payload.withUnsafeBytes { Darwin.write(fd1, $0.baseAddress, $0.count) }
            #expect(slowStarted.wait(timeout: .now() + 3) == .success)
            conn1 = try #require(srvQueue.sync { server.lastAccepted })
            Darwin.close(fd1)
        }

        // Wait deterministically for the server to observe EOF, remove conn1, and run its cancel handler `close(fd)`
        let deadline = Date().addingTimeInterval(2.0)
        while server.activeConnectionCount > 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(server.activeConnectionCount == 0)
        srvQueue.sync {}

        // Client 2: reconnect and send "fast"; MUST receive FRESH_CLIENT_2 (never STALE_CLIENT_1)
        let reply2 = try socketRequest(path: sockPath, Data("fast".utf8))
        let conn2 = try #require(srvQueue.sync { server.lastAccepted })
        #expect(conn2.generation > conn1.generation)
        #expect(String(decoding: reply2, as: UTF8.self) == "FRESH_CLIENT_2")

        if conn2.fd == conn1.fd {
            verifiedExactFDReuse = true
            break
        }
    }
    #expect(verifiedExactFDReuse, "expected Client 2 to reuse Client 1's exact server fd and still drop the stale reply")
}
