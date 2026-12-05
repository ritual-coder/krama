import Foundation

/// Minimal HTTP/1.1 Streamable MCP transport with Bearer-token authentication, bound
/// strictly to `127.0.0.1` (`KRAMA_SPEC.md` Phase 4 step 1: `krm mcp-http`).
public struct MCPHTTPHandler: Sendable {
    public let server: MCPServer
    public let bearerToken: String

    public init(server: MCPServer, bearerToken: String) {
        self.server = server
        self.bearerToken = bearerToken
    }

    public struct Request: Equatable, Sendable {
        public var method: String
        public var path: String
        public var headers: [String: String]
        public var body: Data
    }

    public struct Response: Equatable, Sendable {
        public var status: Int
        public var reason: String
        public var headers: [String: String]
        public var body: Data

        public func serialized() -> Data {
            var lines = ["HTTP/1.1 \(status) \(reason)", "Content-Length: \(body.count)", "Connection: close"]
            for key in headers.keys.sorted() {
                if let val = headers[key] { lines.append("\(key): \(val)") }
            }
            var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            data.append(body)
            return data
        }
    }

    /// Process a parsed HTTP request and return an HTTP response.
    public func handle(_ req: Request) -> Response {
        guard isAuthorized(req.headers["authorization"]) else {
            return Response(
                status: 401,
                reason: "Unauthorized",
                headers: ["Content-Type": "application/json", "WWW-Authenticate": "Bearer"],
                body: Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }
        let cleanPath = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path
        guard cleanPath == "/mcp" else {
            return Response(
                status: 404,
                reason: "Not Found",
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":"not found"}"#.utf8)
            )
        }
        guard req.method.uppercased() == "POST" else {
            return Response(
                status: 405,
                reason: "Method Not Allowed",
                headers: ["Allow": "POST", "Content-Type": "application/json"],
                body: Data(#"{"error":"method not allowed"}"#.utf8)
            )
        }
        guard !req.body.isEmpty else {
            return Response(
                status: 400,
                reason: "Bad Request",
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":"empty JSON-RPC body"}"#.utf8)
            )
        }
        guard let answer = server.handle(req.body) else {
            return Response(status: 202, reason: "Accepted", headers: [:], body: Data())
        }
        return Response(
            status: 200,
            reason: "OK",
            headers: ["Content-Type": "application/json"],
            body: answer
        )
    }

    func isAuthorized(_ authHeader: String?) -> Bool {
        guard !bearerToken.isEmpty, let authHeader else { return false }
        let parts = authHeader.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return constantTimeEqual(Array(parts[1].utf8), Array(bearerToken.utf8))
    }

    private func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    static func parseHeadersOnly(from buffer: Data) -> (method: String, path: String, headers: [String: String], bodyStart: Int)? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else { return nil }
        let headerText = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        return (String(parts[0]), String(parts[1]), headers, headerEnd.upperBound)
    }

    /// Parse one complete HTTP/1.1 message if buffered, returning nil when incomplete.
    public static func parse(from buffer: Data) -> Request? {
        guard let head = parseHeadersOnly(from: buffer) else { return nil }
        let contentLength = Int(head.headers["content-length"] ?? "0") ?? 0
        guard contentLength >= 0, buffer.count - head.bodyStart >= contentLength else { return nil }
        let body = buffer[head.bodyStart..<head.bodyStart.advanced(by: contentLength)]
        return Request(method: head.method, path: head.path, headers: head.headers, body: Data(body))
    }
}

/// Loopback TCP listener (`127.0.0.1`) serving `MCPHTTPHandler`.
public final class MCPHTTPServer: @unchecked Sendable {
    public let requestedPort: UInt16
    public private(set) var port: UInt16 = 0
    private let handler: MCPHTTPHandler
    private let queue = DispatchQueue(label: "krama.mcp.http")
    private var listenSource: DispatchSourceRead?
    private var clients: [Int32: (source: DispatchSourceRead, buffer: Data)] = [:]

    public init(port: UInt16 = 0, handler: MCPHTTPHandler) {
        self.requestedPort = port
        self.handler = handler
    }

    public func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError(description: "HTTP socket() failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw SocketError(description: "cannot bind 127.0.0.1:\(requestedPort): \(reason)")
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        port = UInt16(bigEndian: actual.sin_port)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(from: fd) }
        source.setCancelHandler { Darwin.close(fd) }
        listenSource = source
        source.resume()
    }

    public func stop() {
        listenSource?.cancel()
        listenSource = nil
        queue.async { [self] in
            clients.values.forEach { $0.source.cancel() }
            clients.removeAll()
        }
    }

    private func accept(from listenFD: Int32) {
        let fd = Darwin.accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        guard clients.count < 32 else {
            Darwin.close(fd)
            return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read(fd) }
        source.setCancelHandler { Darwin.close(fd) }
        clients[fd] = (source, Data())
        source.resume()
    }

    private func read(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(fd, &chunk, chunk.count)
        guard n > 0, var state = clients[fd] else {
            clients.removeValue(forKey: fd)?.source.cancel()
            return
        }
        state.buffer.append(contentsOf: chunk[..<n])
        if let partial = MCPHTTPHandler.parseHeadersOnly(from: state.buffer),
           !handler.isAuthorized(partial.headers["authorization"]) {
            let unauth = MCPHTTPHandler.Response(
                status: 401, reason: "Unauthorized",
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":"unauthorized"}"#.utf8)
            ).serialized()
            writeAndClose(fd, data: unauth)
            return
        }
        if state.buffer.count > 1 << 20 {
            let tooLarge = MCPHTTPHandler.Response(
                status: 413, reason: "Payload Too Large",
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":"payload too large"}"#.utf8)
            ).serialized()
            writeAndClose(fd, data: tooLarge)
            return
        }
        if let req = MCPHTTPHandler.parse(from: state.buffer) {
            let reply = handler.handle(req).serialized()
            writeAndClose(fd, data: reply)
        } else {
            clients[fd] = state
        }
    }

    private func writeAndClose(_ fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if sent > 0 { offset += sent; continue }
                if sent < 0 && errno == EINTR { continue }
                break
            }
        }
        clients.removeValue(forKey: fd)?.source.cancel()
    }
}
