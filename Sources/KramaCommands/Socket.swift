import Foundation

public struct SocketError: Error, CustomStringConvertible {
    public let description: String
}

/// Where the app listens and the CLI connects: `$KRAMA_SOCKET` if set, else a per-user
/// file in the system's temporary folder. Panes get `KRAMA_SOCKET` in their environment.
public func defaultSocketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
    environment["KRAMA_SOCKET"] ?? NSTemporaryDirectory() + "krama-\(getuid()).sock"
}

private func makeAddress(_ path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else { throw SocketError(description: "socket path too long (\(path.utf8.count) bytes, limit \(capacity - 1)): \(path)") }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: path.utf8)  // the rest is already zero, so it is terminated
    }
    return address
}

private func withSockaddr<T>(_ address: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &address) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

@discardableResult
private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

private func configureClientSocket(_ fd: Int32) {
    _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var sendBuf: Int32 = 262_144
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuf, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
}

/// A Unix-domain socket server speaking one request per line, one response per line.
/// Only the current user can connect (mode 0600).
public final class SocketServer: @unchecked Sendable {
    public let path: String
    private let queue: DispatchQueue
    private let asyncHandler: @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void
    private var listener: DispatchSourceRead?
    private var nextConnectionGeneration: UInt64 = 1
    private var connections: [Int32: (generation: UInt64, source: DispatchSourceRead, buffer: Data)] = [:]  // touched on `queue` only
    internal var lastAccepted: (fd: Int32, generation: UInt64)?  // touched on `queue` only (for tests)
    internal var activeConnectionCount: Int { queue.sync { connections.count } }
    /// Connections that asked for `events`, with the kinds each wants (empty: all).
    private var listeners: [Int32: Set<String>] = [:]
    /// The event kinds the app sends, so a filter with a misspelt kind is refused.
    public var eventKinds: Set<String> = []
    /// Whether `events` may be asked for (Settings › Connections). Turned off, listeners are
    /// dropped. Set on the server's queue.
    public var eventsEnabled = true {
        didSet {
            guard !eventsEnabled else { return }
            for fd in listeners.keys { connections.removeValue(forKey: fd)?.source.cancel() }
            listeners.removeAll()
        }
    }

    /// - Parameter handler: called on `queue` with one request line; returns the response synchronously.
    public init(path: String, queue: DispatchQueue, handler: @escaping @Sendable (Data) -> Data) {
        self.path = path
        self.queue = queue
        self.asyncHandler = { data, reply in reply(handler(data)) }
    }

    /// - Parameter asyncHandler: called on `queue` with one request line; invokes `reply` on any queue when ready.
    public init(path: String, queue: DispatchQueue, asyncHandler: @escaping @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void) {
        self.path = path
        self.queue = queue
        self.asyncHandler = asyncHandler
    }

    public func start() throws {
        var address = try makeAddress(path)
        // A socket file left by a crash would block bind. Remove it only if nothing answers,
        // so a second Krama never steals the first one's socket.
        if FileManager.default.fileExists(atPath: path) {
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            let alive = withSockaddr(&address) { connect(probe, $0, $1) } == 0
            close(probe)
            guard !alive else { throw SocketError(description: "another Krama is already listening on \(path)") }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError(description: "socket() failed: \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        let previousMask = umask(0o177)  // so the file is created 0600, with no window where it is wider
        let bound = withSockaddr(&address) { bind(fd, $0, $1) }
        umask(previousMask)
        guard bound == 0, listen(fd, 8) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw SocketError(description: "cannot listen on \(path): \(reason)")
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(from: fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        listener = source
    }

    public func stop() {
        listener?.cancel(); listener = nil
        unlink(path)
        queue.async { [self] in
            connections.values.forEach { $0.source.cancel() }
            connections.removeAll()
        }
    }

    private func accept(from listenFD: Int32) {
        let fd = Darwin.accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        configureClientSocket(fd)  // a vanished client must not kill the app
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read(fd) }
        source.setCancelHandler { close(fd) }
        let generation = nextConnectionGeneration
        nextConnectionGeneration &+= 1
        connections[fd] = (generation, source, Data())
        lastAccepted = (fd, generation)
        source.resume()
    }

    private func read(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(fd, &chunk, chunk.count)
        guard n > 0, var connection = connections[fd] else {
            connections.removeValue(forKey: fd)?.source.cancel()
            listeners[fd] = nil
            return
        }
        connection.buffer.append(contentsOf: chunk[..<n])
        // shortcut: a request line is limited to 1 MB; a client that sends more without a
        // newline is dropped. Raise it if commands ever carry large payloads inline.
        guard connection.buffer.count <= 1 << 20 else {
            listeners[fd] = nil
            connections.removeValue(forKey: fd)?.source.cancel()
            return
        }
        while let newline = connection.buffer.firstIndex(of: 0x0A) {
            let line = connection.buffer[connection.buffer.startIndex..<newline]
            connection.buffer = connection.buffer[connection.buffer.index(after: newline)...]
            guard !line.isEmpty else { continue }
            if listeners[fd] != nil { continue }  // a listener only listens
            if let kinds = subscription(Data(line)) {
                let unknown = kinds.subtracting(eventKinds).sorted()
                let payload: JSONValue
                if !eventsEnabled {
                    payload = .object(["jsonrpc": .string("2.0"), "id": .null, "error": .object([
                        "code": .number(-32000),
                        "message": .string("events are off: turn them on in Krama › Settings › Agents (or events = true under [agents] in config.toml)")
                    ])])
                } else if !unknown.isEmpty {
                    payload = .object(["jsonrpc": .string("2.0"), "id": .null, "error": .object([
                        "code": .number(-32602),
                        "message": .string("unknown event kind: \(unknown.joined(separator: ", ")). Kinds: \(eventKinds.sorted().joined(separator: ", "))")
                    ])])
                } else {
                    listeners[fd] = kinds
                    payload = .object(["jsonrpc": .string("2.0"), "id": .null, "result": .object([
                        "listening": .string(kinds.isEmpty ? "all" : kinds.sorted().joined(separator: ","))
                    ])])
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var response = (try? encoder.encode(payload)) ?? Data()
                response.append(0x0A)
                writeAll(fd, response)
                if listeners[fd] != nil {
                    // Events are written without waiting: one that cannot be taken at once drops the listener.
                    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                }
                continue
            }
            let lineData = Data(line)
            let connGeneration = connection.generation
            asyncHandler(lineData) { [weak self] response in
                guard let self else { return }
                var framed = response
                framed.append(0x0A)
                let outData = framed
                self.queue.async { [weak self] in
                    guard let self, self.connections[fd]?.generation == connGeneration else { return }
                    writeAll(fd, outData)
                }
            }
        }
        connections[fd] = connection
    }
}

extension SocketServer {
    /// `{"method":"events","params":{"filter":"a,b"}}`: the kinds asked for (empty: all), or
    /// nil for any other request.
    fileprivate func subscription(_ line: Data) -> Set<String>? {
        struct Request: Decodable { var method: String?; var params: [String: JSONValue]? }
        guard let request = try? JSONDecoder().decode(Request.self, from: line), request.method == "events" else { return nil }
        let filter = request.params?["filter"]?.stringValue ?? ""
        return Set(filter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// Send an event to every listener that wants its kind: one JSON line,
    /// `{"event": kind, "time": ..., fields...}`. Call on the server's queue.
    ///
    /// shortcut: a listener that cannot take a line at once (its reader stalled) is dropped,
    /// so Krama never waits on it; add a bounded buffer per listener if agents miss events.
    public func broadcast(_ kind: String, _ fields: [String: JSONValue] = [:]) {
        guard !listeners.isEmpty else { return }
        var message = fields
        message["event"] = .string(kind)
        message["time"] = .string(ISO8601DateFormatter().string(from: Date()))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? encoder.encode(JSONValue.object(message)) else { return }
        line.append(0x0A)
        for (fd, kinds) in listeners where kinds.isEmpty || kinds.contains(kind) {
            let sent = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if sent != line.count {
                listeners[fd] = nil
                connections.removeValue(forKey: fd)?.source.cancel()
            }
        }
    }
}

/// Ask for events and hand each line to `onLine` until it returns false or the app closes
/// the connection. The first line is the answer to the request (or its error).
public func socketStream(path: String, _ request: Data, onLine: (Data) -> Bool) throws {
    var address = try makeAddress(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SocketError(description: "socket() failed") }
    defer { close(fd) }
    configureClientSocket(fd)
    guard withSockaddr(&address, { connect(fd, $0, $1) }) == 0 else {
        throw SocketError(description: "cannot reach Krama at \(path): \(String(cString: strerror(errno))). Is the app running?")
    }
    var line = request
    line.append(0x0A)
    guard writeAll(fd, line) else { throw SocketError(description: "could not send the request") }
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &chunk, chunk.count)
        guard n > 0 else { return }
        buffer.append(contentsOf: chunk[..<n])
        while let newline = buffer.firstIndex(of: 0x0A) {
            let one = buffer[buffer.startIndex..<newline]
            buffer = buffer[buffer.index(after: newline)...]
            if !onLine(Data(one)) { return }
        }
    }
}

/// Send one request line and wait for the one response line. For the CLI and tests.
public func socketRequest(path: String, _ request: Data) throws -> Data {
    var address = try makeAddress(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SocketError(description: "socket() failed") }
    defer { close(fd) }
    configureClientSocket(fd)
    guard withSockaddr(&address, { connect(fd, $0, $1) }) == 0 else {
        throw SocketError(description: "cannot reach Krama at \(path): \(String(cString: strerror(errno))). Is the app running?")
    }
    var line = request
    line.append(0x0A)
    guard writeAll(fd, line) else { throw SocketError(description: "could not send the request") }

    var response = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while !response.contains(0x0A) {
        let n = read(fd, &chunk, chunk.count)
        guard n > 0 else { throw SocketError(description: "Krama closed the connection without answering") }
        response.append(contentsOf: chunk[..<n])
    }
    return response.prefix { $0 != 0x0A }
}
