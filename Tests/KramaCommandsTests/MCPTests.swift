import Foundation
import Testing
@testable import KramaCommands

/// A fake app: two commands, and a record of the calls that reached it.
private final class FakeApp: @unchecked Sendable {
    var calls: [(String, [String: JSONValue])] = []
    let specs = [CommandSpec("ls", "List the panes", effect: .readOnly),
                 CommandSpec("screenshot", "A picture", effect: .readOnly),
                 CommandSpec("preview", "Show a file", params: [CommandParam("file", .path, "the file"),
                                                               CommandParam("mute", .bool, required: false, "silent")], effect: .editsGraph)]
    func call(_ method: String, _ params: [String: JSONValue]) throws -> JSONValue {
        if method == "commands" { return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(specs)) }
        calls.append((method, params))
        if method == "preview", params["file"] == .string("/missing.png") { throw CommandError("cannot read /missing.png") }
        if method == "screenshot" { return .object(["of": .string("canvas"), "png": .string("iVBORw0KGgo=")]) }
        return method == "ls" ? .array([.object(["name": .string("terminal1")])]) : .string("pic.png")
    }
}

private func ask(_ server: MCPServer, _ json: String) throws -> [String: JSONValue] {
    let data = try #require(server.handle(Data(json.utf8)))
    #expect(!data.contains(UInt8(ascii: "\n")))  // one message, one line
    guard case .object(let message) = try JSONDecoder().decode(JSONValue.self, from: data) else { Issue.record("not an object"); return [:] }
    return message
}

@Test func mcpServerListsAndCallsTheAppsCommands() throws {
    let app = FakeApp()
    let server = MCPServer(workingDirectory: "/work") { try app.call($0, $1) }

    let hello = try ask(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
    #expect(hello["id"] == .number(1))
    guard case .object(let info)? = hello["result"] else { Issue.record("no result"); return }
    #expect(info["protocolVersion"] == .string("2025-03-26"))  // the client's version, when spoken
    #expect(server.handle(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)  // no answer

    let list = try ask(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
    guard case .object(let r)? = list["result"], case .array(let tools)? = r["tools"], tools.count == 3,
          case .object(let preview) = tools[2], case .object(let schema)? = preview["inputSchema"],
          case .object(let props)? = schema["properties"], case .object(let mute)? = props["mute"],
          case .object(let notes)? = preview["annotations"] else { Issue.record("tools/list shape: \(list)"); return }
    #expect(preview["name"] == .string("preview"))
    #expect(schema["required"] == .array([.string("file")]))
    #expect(mute["type"] == .string("boolean"))
    #expect(notes["readOnlyHint"] == .bool(false))

    let ok = try ask(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"preview","arguments":{"file":"clips/a.mov"}}}"#)
    #expect(app.calls.last?.1["file"] == .string("/work/clips/a.mov"))  // relative to the agent's folder
    guard case .object(let done)? = ok["result"], case .array(let content)? = done["content"], case .object(let first) = content[0] else {
        Issue.record("tools/call shape: \(ok)"); return
    }
    #expect(done["isError"] == .bool(false) && first["text"] == .string("pic.png"))

    let refused = try ask(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"preview","arguments":{"file":"/missing.png"}}}"#)
    guard case .object(let bad)? = refused["result"] else { Issue.record("no result: \(refused)"); return }
    #expect(bad["isError"] == .bool(true))  // the agent reads why, as a tool result

    let shot = try ask(server, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"screenshot"}}"#)
    guard case .object(let seen)? = shot["result"], case .array(let parts)? = seen["content"], case .object(let image) = parts[0] else {
        Issue.record("screenshot shape: \(shot)"); return
    }
    #expect(image["type"] == .string("image") && image["mimeType"] == .string("image/png") && image["data"] == .string("iVBORw0KGgo="))

    let unknown = try ask(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope"}}"#)
    #expect(unknown["error"] != nil && unknown["result"] == nil)
    let strange = try ask(server, #"{"jsonrpc":"2.0","id":6,"method":"prompts/list"}"#)
    guard case .object(let error)? = strange["error"] else { Issue.record("no error"); return }
    #expect(error["code"] == .number(-32601))
}

@Test func mcpServerListsAndReadsGraphResources() throws {
    let app = FakeApp()
    let specs = [
        CommandSpec("ls", "List panes", effect: .readOnly),
        CommandSpec("inspect", "Inspect graph", effect: .readOnly),
    ]
    let server = MCPServer(workingDirectory: "/work") { method, params in
        if method == "commands" { return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(specs)) }
        if method == "inspect" { return .object(["selected": .string("terminal1")]) }
        return try app.call(method, params)
    }

    let list = try ask(server, #"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#)
    guard case .object(let r)? = list["result"], case .array(let resources)? = r["resources"] else {
        Issue.record("resources/list shape: \(list)"); return
    }
    let uris = resources.compactMap { res -> String? in
        if case .object(let o) = res { return o["uri"]?.stringValue }
        return nil
    }
    #expect(uris.contains("krama://graph") && uris.contains("krama://commands"))

    let read = try ask(server, #"{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"krama://graph"}}"#)
    guard case .object(let rr)? = read["result"], case .array(let contents)? = rr["contents"],
          case .object(let first) = contents.first else {
        Issue.record("resources/read shape: \(read)"); return
    }
    #expect(first["uri"] == .string("krama://graph"))
    #expect(first["text"]?.stringValue?.contains("terminal1") == true)
}

@Test func mcpHTTPHandlerChecksAuthAndServesLoopbackRoundTrip() throws {
    let app = FakeApp()
    let mcp = MCPServer(workingDirectory: "/work") { try app.call($0, $1) }
    let http = MCPHTTPHandler(server: mcp, bearerToken: "secret-token")

    let unauth = http.handle(.init(method: "POST", path: "/mcp", headers: [:], body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)))
    #expect(unauth.status == 401)

    let wrongToken = http.handle(.init(method: "POST", path: "/mcp", headers: ["authorization": "Bearer nope"], body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)))
    #expect(wrongToken.status == 401)

    // Empty bearerToken must never bypass authentication
    let emptyTokenHandler = MCPHTTPHandler(server: mcp, bearerToken: "")
    let emptyResp = emptyTokenHandler.handle(.init(method: "POST", path: "/mcp", headers: [:], body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)))
    #expect(emptyResp.status == 401)

    let notFound = http.handle(.init(method: "POST", path: "/other", headers: ["authorization": "Bearer secret-token"], body: Data()))
    #expect(notFound.status == 404)

    let getMethod = http.handle(.init(method: "GET", path: "/mcp", headers: ["authorization": "Bearer secret-token"], body: Data()))
    #expect(getMethod.status == 405)

    let notif = http.handle(.init(method: "POST", path: "/mcp", headers: ["authorization": "Bearer secret-token"], body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)))
    #expect(notif.status == 202)

    let server = MCPHTTPServer(port: 0, handler: http)
    try server.start()
    defer { server.stop() }
    #expect(server.port > 0)

    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { Darwin.close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = server.port.bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(connected == 0)

    let payload = #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"ls","arguments":{}}}"#
    let rawReq = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-token\r\nContent-Type: application/json\r\nContent-Length: \(payload.utf8.count)\r\n\r\n\(payload)"
    let reqBytes = Array(rawReq.utf8)
    _ = reqBytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }

    var replyData = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n <= 0 { break }
        replyData.append(contentsOf: buf[..<n])
    }
    let reply = String(decoding: replyData, as: UTF8.self)
    #expect(reply.contains("HTTP/1.1 200 OK"))
    #expect(reply.contains("terminal1"))
}

@Test func mcpServerExposesCanvasAliasesWhenInspectAndProbeExist() throws {
    let calls = Box<[(String, [String: JSONValue])]>([])
    let specs = [
        CommandSpec("ls", "List the panes", effect: .readOnly),
        CommandSpec("inspect", "Inspect node or graph", params: [CommandParam("node", .string, required: false, "node")], effect: .readOnly),
        CommandSpec("probe", "Diagnostics", params: [CommandParam("node", .string, required: false, "node")], effect: .readOnly),
        CommandSpec("screenshot", "A picture", params: [CommandParam("node", .string, required: false, "node"),
                                                         CommandParam("out", .path, required: false, "out")], effect: .readOnly),
    ]
    let server = MCPServer(workingDirectory: "/work") { method, params in
        if method == "commands" { return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(specs)) }
        calls.value.append((method, params))
        if method == "screenshot" { return .object(["of": .string("canvas"), "png": .string("iVBORw0KGgo=")]) }
        if method == "probe" { return .object(["fps": .number(60)]) }
        return .object(["selected": .string("terminal1")])
    }
    let list = try ask(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
    guard case .object(let r)? = list["result"], case .array(let tools)? = r["tools"] else {
        Issue.record("tools/list shape: \(list)"); return
    }
    let names = tools.compactMap { tool -> String? in if case .object(let o) = tool { return o["name"]?.stringValue }; return nil }
    #expect(names.contains("canvas.capture_frame"))
    #expect(names.contains("canvas.inspect_graph"))
    #expect(names.contains("canvas.diagnostics"))

    _ = try ask(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"canvas.inspect_graph","arguments":{}}}"#)
    #expect(calls.value.last?.0 == "inspect")
    _ = try ask(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"canvas_diagnostics","arguments":{}}}"#)
    #expect(calls.value.last?.0 == "probe")
    let cap = try ask(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"canvas.capture_frame","arguments":{"out":"shot.png"}}}"#)
    #expect(calls.value.last?.0 == "screenshot")
    #expect(calls.value.last?.1["out"] == .string("/work/shot.png"))
    guard case .object(let capResult)? = cap["result"] else { Issue.record("no cap result"); return }
    #expect(capResult["isError"] == .bool(false))
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
