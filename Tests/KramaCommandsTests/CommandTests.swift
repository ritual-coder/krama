import Foundation
import Testing
@testable import KramaCommands

@MainActor
private func makeRegistry() -> CommandRegistry {
    let registry = CommandRegistry()
    registry.register(CommandSpec("add", "Add two numbers",
                                  params: [CommandParam("a", .number, "first"), CommandParam("b", .number, required: false, "second")],
                                  effect: .readOnly)) { args in
        guard case .number(let a) = args["a"] else { return .null }
        if case .number(let b) = args["b"] { return .number(a + b) }
        return .number(a)
    }
    registry.register(CommandSpec("refuse", "Always fails", effect: .readOnly)) { _ in throw CommandError("no") }
    return registry
}

private func rpc(_ json: String) -> Data { Data(json.utf8) }
private func decode(_ data: Data) throws -> [String: JSONValue] {
    try JSONDecoder().decode([String: JSONValue].self, from: data)
}

@MainActor @Test func argumentsAreCheckedAgainstTheDescription() throws {
    let r = makeRegistry()
    #expect(try r.call("add", ["a": .number(2), "b": .number(3)]) == .number(5))
    #expect(try r.call("add", ["a": .number(2)]) == .number(2))                      // b is optional
    #expect(throws: CommandError("add: missing 'a'", code: CommandError.invalidParams)) { try r.call("add") }
    #expect(throws: CommandError("add: 'a' must be a number", code: CommandError.invalidParams)) { try r.call("add", ["a": .string("2")]) }
    #expect(throws: CommandError("add: unknown parameter 'c'", code: CommandError.invalidParams)) { try r.call("add", ["a": .number(1), "c": .null]) }
    #expect(throws: CommandError("unknown command 'nope'", code: CommandError.unknownCommand)) { try r.call("nope") }
}

@MainActor @Test func commandsDescribeThemselves() throws {
    guard case .array(let specs) = try makeRegistry().call("commands") else { Issue.record("not an array"); return }
    let names = specs.compactMap { if case .object(let o) = $0 { return o["name"]?.stringValue }; return nil }
    #expect(names == ["add", "commands", "refuse"])
}

@MainActor @Test func jsonRPCRequestsAlwaysGetAResponse() throws {
    let r = makeRegistry()
    let ok = try decode(r.handle(rpc(#"{"jsonrpc":"2.0","id":7,"method":"add","params":{"a":1,"b":2}}"#)))
    #expect(ok["id"] == .number(7) && ok["result"] == .number(3) && ok["error"] == nil)

    func errorCode(_ request: String) throws -> JSONValue? {
        guard case .object(let e) = try decode(r.handle(rpc(request)))["error"] else { return nil }
        return e["code"]
    }
    #expect(try errorCode("this is not json") == .number(-32700))
    #expect(try errorCode(#"{"jsonrpc":"1.0","id":1,"method":"add"}"#) == .number(-32600))
    #expect(try errorCode(#"{"jsonrpc":"2.0","id":1,"method":"nope"}"#) == .number(-32601))
    #expect(try errorCode(#"{"jsonrpc":"2.0","id":1,"method":"add","params":{}}"#) == .number(-32602))
    #expect(try errorCode(#"{"jsonrpc":"2.0","id":1,"method":"refuse"}"#) == .number(-32000))
}

@MainActor @Test func allowExternalGatesSideEffectCommands() throws {
    let r = CommandRegistry()
    r.register(CommandSpec("danger", "External action", effect: .externalSideEffect)) { _ in .string("ok") }
    #expect(try r.call("danger") == .string("ok"))
    r.allowExternal = false
    #expect(throws: CommandError.self) { try r.call("danger") }
}

@Test func socketCarriesRequestsAndIsPrivate() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let path = root.appendingPathComponent(".build/test-\(getpid()).sock").path
    let queue = DispatchQueue(label: "test-socket")
    let server = SocketServer(path: path, queue: queue) { request in Data("echo:".utf8) + request }
    try server.start()
    defer { server.stop() }

    #expect(try socketRequest(path: path, Data("one".utf8)) == Data("echo:one".utf8))
    #expect(try socketRequest(path: path, Data("two".utf8)) == Data("echo:two".utf8))
    // Exceeds macOS AF_UNIX default 8 KB SO_SNDBUF and exercises partial-write looping.
    let large = Data(repeating: UInt8(ascii: "x"), count: 262_144)
    #expect(try socketRequest(path: path, large) == Data("echo:".utf8) + large)
    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    #expect(mode == 0o600)

    // A second server must not take over a socket that something is answering on.
    #expect(throws: SocketError.self) { try SocketServer(path: path, queue: queue) { $0 }.start() }
    #expect(try socketRequest(path: path, Data("still".utf8)) == Data("echo:still".utf8))

    server.stop()
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(throws: SocketError.self) { try socketRequest(path: path, Data("gone".utf8)) }
}

@Test func eventsReachListenersThatWantThem() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let path = root.appendingPathComponent(".build/test-events-\(getpid()).sock").path
    let queue = DispatchQueue(label: "test-events")
    let server = SocketServer(path: path, queue: queue) { _ in Data("plain".utf8) }
    server.eventKinds = ["pane_opened", "shader_error"]
    try server.start()
    defer { server.stop() }

    // A misspelt kind is refused, naming the real ones.
    var refusal = Data()
    try socketStream(path: path, Data(#"{"method":"events","params":{"filter":"pane_open"}}"#.utf8)) { refusal = $0; return false }
    #expect(String(decoding: refusal, as: UTF8.self).contains("unknown event kind: pane_open"))

    // Special JSON characters in filter cannot break response JSON framing.
    var quoted = Data()
    try socketStream(path: path, Data(#"{"method":"events","params":{"filter":"bad\"kind\\x"}}"#.utf8)) { quoted = $0; return false }
    let decodedQuoted = try JSONDecoder().decode([String: JSONValue].self, from: quoted)
    #expect(decodedQuoted["error"] != nil)

    let listening = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    let lines = LockedLines()
    DispatchQueue.global().async {
        try? socketStream(path: path, Data(#"{"method":"events","params":{"filter":"shader_error"}}"#.utf8)) { line in
            lines.append(line)
            if lines.count == 1 { listening.signal(); return true }  // the answer: now listening
            return false  // one event is enough
        }
        done.signal()
    }
    #expect(listening.wait(timeout: .now() + 5) == .success)
    queue.sync {
        server.broadcast("pane_opened", ["name": .string("a.png")])  // not asked for
        server.broadcast("shader_error", ["name": .string("x.fs"), "error": .string("line 3: oops")])
    }
    #expect(done.wait(timeout: .now() + 5) == .success)
    let event = try JSONDecoder().decode([String: JSONValue].self, from: lines.all[1])
    #expect(event["event"] == .string("shader_error") && event["error"] == .string("line 3: oops"))
    #expect(lines.count == 2)  // the pane_opened event never came

    #expect(try socketRequest(path: path, Data("ordinary".utf8)) == Data("plain".utf8))  // requests still work

    // Turned off: a listener is disconnected and new ones are refused.
    let dropped = DispatchSemaphore(value: 0)
    let listening2 = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        try? socketStream(path: path, Data(#"{"method":"events"}"#.utf8)) { _ in listening2.signal(); return true }
        dropped.signal()  // the connection ended
    }
    #expect(listening2.wait(timeout: .now() + 5) == .success)
    queue.sync { server.eventsEnabled = false }
    #expect(dropped.wait(timeout: .now() + 5) == .success)
    var off = Data()
    try socketStream(path: path, Data(#"{"method":"events"}"#.utf8)) { off = $0; return false }
    #expect(String(decoding: off, as: UTF8.self).contains("events are off"))
}

@MainActor @Test func showModeLockRestrictsRegistryToAllowList() throws {
    let r = makeRegistry()
    r.showModeLocked = true
    r.showModeAllowList = ["commands", "add"]
    #expect(try r.call("add", ["a": .number(4), "b": .number(5)]) == .number(9))
    #expect(throws: CommandError("refuse: blocked while Show Mode is active")) { try r.call("refuse") }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    func append(_ line: Data) { lock.lock(); lines.append(line); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return lines.count }
    var all: [Data] { lock.lock(); defer { lock.unlock() }; return lines }
}
