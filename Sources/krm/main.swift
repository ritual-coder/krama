// krm: the command-line client for Krama. It knows no commands itself: it asks the running app
// which ones exist and how their parameters are ordered, then sends one of them.
//
//   krm                        list commands
//   krm <command> [values...] [--name value]
//   krm events [--filter kinds] what happens in Krama, one JSON line per event
//   krm mcp-stdio              Krama as an MCP server for agents, over stdin and stdout
//   krm mcp-http [--port N] [--token T]  Krama as a loopback Streamable HTTP MCP server
//
// Values without a name fill the command's parameters in their declared order; a node name
// or file name may contain spaces without quotes.
import Foundation
import KramaCommands

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("krm: \(message)\n".utf8))
    exit(1)
}

/// Send one command and return its result, or exit with the error it reported.
func call(_ method: String, _ params: [String: JSONValue], socket: String) -> JSONValue {
    struct Request: Encodable { var jsonrpc = "2.0"; var id = 1; var method: String; var params: [String: JSONValue] }
    struct Failure: Decodable { var message: String }
    struct Response: Decodable { var result: JSONValue?; var error: Failure? }
    do {
        let data = try socketRequest(path: socket, try JSONEncoder().encode(Request(method: method, params: params)))
        let response = try JSONDecoder().decode(Response.self, from: data)
        if let error = response.error { fail(error.message) }
        return response.result ?? .null
    } catch {
        fail("\(error)")
    }
}

func render(_ value: JSONValue) -> String {
    if case .string(let s) = value { return s }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
}

let socket = defaultSocketPath()
var arguments = Array(CommandLine.arguments.dropFirst())

// `krm mcp-stdio`: Krama as an MCP server for agents (Claude Code, Gemini CLI). Messages in
// on stdin, answers out on stdout, one per line; nothing else is printed to stdout. Each
// tool call goes to the running app, so this may start before Krama does.
if arguments.first == "mcp-stdio" {
    struct Request: Encodable { var jsonrpc = "2.0"; var id = 1; var method: String; var params: [String: JSONValue]; var mcp = true }
    struct Failure: Decodable { var code: Int; var message: String }
    struct Response: Decodable { var result: JSONValue?; var error: Failure? }
    let server = MCPServer(workingDirectory: FileManager.default.currentDirectoryPath) { method, params in
        let data: Data
        do { data = try socketRequest(path: socket, try JSONEncoder().encode(Request(method: method, params: params))) } catch {
            throw CommandError("Krama is not running (no answer at \(socket)): \(error)")
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        if let error = response.error { throw CommandError(error.message, code: error.code) }
        return response.result ?? .null
    }
    while let line = readLine(strippingNewline: true) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let answer = server.handle(Data(line.utf8)) else { continue }
        FileHandle.standardOutput.write(answer + Data("\n".utf8))
    }
    exit(0)
}

// `krm mcp-http [--port N] [--token T]`: loopback HTTP MCP server with Bearer auth.
if arguments.first == "mcp-http" {
    struct Request: Encodable { var jsonrpc = "2.0"; var id = 1; var method: String; var params: [String: JSONValue]; var mcp = true }
    struct Failure: Decodable { var code: Int; var message: String }
    struct Response: Decodable { var result: JSONValue?; var error: Failure? }
    var port: UInt16 = 3742
    var token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    if let i = arguments.firstIndex(of: "--port"), i + 1 < arguments.count, let parsed = UInt16(arguments[i + 1]) { port = parsed }
    if let i = arguments.firstIndex(of: "--token"), i + 1 < arguments.count {
        token = arguments[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty { fail("--token cannot be empty") }
    }
    let mcp = MCPServer(workingDirectory: FileManager.default.currentDirectoryPath) { method, params in
        let data: Data
        do { data = try socketRequest(path: socket, try JSONEncoder().encode(Request(method: method, params: params))) } catch {
            throw CommandError("Krama is not running (no answer at \(socket)): \(error)")
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        if let error = response.error { throw CommandError(error.message, code: error.code) }
        return response.result ?? .null
    }
    let http = MCPHTTPServer(port: port, handler: MCPHTTPHandler(server: mcp, bearerToken: token))
    do { try http.start() } catch { fail("\(error)") }
    print("URL: http://127.0.0.1:\(http.port)/mcp")
    print("Token: \(token)")
    fflush(stdout)
    dispatchMain()
}

// `krm events [--filter kind,kind]`: what happens in Krama, one JSON line per event, until
// Ctrl+C. The kinds are listed when a filter names one that does not exist.
if arguments.first == "events" {
    var filter = ""
    if let i = arguments.firstIndex(of: "--filter"), i + 1 < arguments.count { filter = arguments[i + 1] }
    else if arguments.count > 1, !arguments[1].hasPrefix("--") { filter = arguments[1] }
    let request = try! JSONEncoder().encode(["jsonrpc": JSONValue.string("2.0"), "method": .string("events"),
                                            "params": .object(["filter": .string(filter)])])
    var first = true
    do {
        try socketStream(path: socket, request) { line in
            if first {  // the answer: listening, or why not
                first = false
                struct Answer: Decodable { struct Failure: Decodable { var message: String }; var error: Failure? }
                if let failure = (try? JSONDecoder().decode(Answer.self, from: line))?.error { fail(failure.message) }
                return true
            }
            FileHandle.standardOutput.write(line + Data("\n".utf8))
            return true
        }
    } catch {
        fail("\(error)")
    }
    exit(0)
}

guard case .array(let rawSpecs) = call("commands", [:], socket: socket),
      let specs = try? JSONDecoder().decode([CommandSpec].self, from: JSONEncoder().encode(rawSpecs))
else { fail("the app did not describe its commands") }

if arguments.isEmpty || arguments[0] == "help" || arguments[0] == "--help" {
    for spec in specs {
        let params = spec.params.map { $0.required ? "<\($0.name)>" : "[\($0.name)]" }.joined(separator: " ")
        print("  krm \(spec.name) \(params)".padding(toLength: 40, withPad: " ", startingAt: 0) + " \(spec.summary)")
    }
    print("  krm events [--filter kinds]".padding(toLength: 40, withPad: " ", startingAt: 0) + " What happens in Krama, one JSON line per event, until Ctrl+C")
    print("  krm mcp-stdio".padding(toLength: 40, withPad: " ", startingAt: 0) + " Krama as an MCP server for agents (Claude Code, Gemini CLI), over stdin and stdout")
    print("  krm mcp-http [--port N] [--token T]".padding(toLength: 40, withPad: " ", startingAt: 0) + " Loopback Streamable HTTP MCP server with Bearer auth")
    exit(0)
}

let name = arguments.removeFirst()
guard let spec = specs.first(where: { $0.name == name }) else { fail("unknown command '\(name)'. Run 'krm' to list commands.") }

/// Turn the text of one argument into the kind its parameter declares.
func value(_ text: String, for param: CommandParam) -> JSONValue {
    switch param.kind {
    case .string: return .string(text)
    case .path:  // the app's working directory is not ours
        return .string(URL(fileURLWithPath: text, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path)
    case .number:
        guard let n = Double(text) else { fail("\(name): '\(param.name)' must be a number, got '\(text)'") }
        return .number(n)
    case .bool:
        guard text == "true" || text == "false" else { fail("\(name): '\(param.name)' must be true or false, got '\(text)'") }
        return .bool(text == "true")
    }
}

var params: [String: JSONValue] = [:]
var words: [String] = []
var index = 0
while index < arguments.count {
    let argument = arguments[index]
    if argument.hasPrefix("--") {
        let key = String(argument.dropFirst(2))
        guard let param = spec.params.first(where: { $0.name == key }) else { fail("\(name): unknown option '\(argument)'") }
        // A switch on its own means true: `--invert` as well as `--invert true`.
        if param.kind == .bool, index + 1 == arguments.count || !["true", "false"].contains(arguments[index + 1]) {
            params[key] = .bool(true)
            index += 1
            continue
        }
        // `--range 0 180`: a range is two numbers.
        if key == "range", index + 2 < arguments.count, Double(arguments[index + 1]) != nil, Double(arguments[index + 2]) != nil {
            params[key] = .string(arguments[index + 1] + " " + arguments[index + 2])
            index += 3
            continue
        }
        guard index + 1 < arguments.count else { fail("\(name): '\(argument)' needs a value") }
        params[key] = value(arguments[index + 1], for: param)
        index += 2
    } else {
        words.append(argument)
        index += 1
    }
}

// A `folder` not given is the folder krm runs in (`krm agent claude` starts the agent here).
if let folder = spec.params.first(where: { $0.name == "folder" && $0.kind == .path }), params[folder.name] == nil {
    params[folder.name] = .string(FileManager.default.currentDirectoryPath)
}

// Values without a name fill the parameters not given by name, in order. When the first
// one is a node name or a file, it takes every word except those the required parameters
// after it need, so names with spaces work without quotes:
//   krm edit My Song.mp3 volume 0.5   ->  node "My Song.mp3", setting volume, value 0.5
let open = spec.params.filter { params[$0.name] == nil }
if let first = open.first, !words.isEmpty {
    let rest = Array(open.dropFirst())
    let joinsWords = first.kind == .path || first.name == "node" || first.name == "expression"
    let reserved = joinsWords ? rest.filter(\.required).count : 0
    let take = joinsWords ? max(1, words.count - reserved) : 1
    params[first.name] = value(words.prefix(take).joined(separator: " "), for: first)
    let remaining = words.dropFirst(take)
    guard remaining.count <= rest.count else {
        fail("\(name): too many values. Usage: krm \(name) \(spec.params.map { "<\($0.name)>" }.joined(separator: " "))")
    }
    for (param, word) in zip(rest, remaining) { params[param.name] = value(word, for: param) }
}

let result = call(name, params, socket: socket)
// A picture (`krm screenshot` without --out): saved in the current folder, its path printed.
if case .object(let picture) = result, case .string(let base64)? = picture["png"], let png = Data(base64Encoded: base64) {
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let what = (picture["of"]?.stringValue ?? "canvas").replacingOccurrences(of: "/", with: "-")
    let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("krama-\(what)-\(stamp.string(from: Date())).png")
    do { try png.write(to: file) } catch { fail("could not save \(file.path): \(error.localizedDescription)") }
    print(file.path)
} else if result != .null {
    print(render(result))
}
