import Darwin
import Foundation
import os

/// OSCQuery 1.0 protocol server and client browser (`KRAMA_SPEC.md` §8.2, Phase 10 item 4).
///
/// Serves Krama's entire live node/parameter tree over HTTP/JSON so external tools
/// (TouchDesigner, Chataigne, VDMX, Max/MSP, etc.) automatically discover every parameter,
/// type, range, and current value — and can also browse remote apps' OSCQuery trees.
public struct OSCQueryNode: Sendable, Equatable {
    public var fullPath: String
    public var description: String?
    public var typeTag: String?       // "f", "i", "T", "F", "s", "N"
    public var access: Int?           // 0=none, 1=read, 2=write, 3=read+write
    public var rangeMin: Double?
    public var rangeMax: Double?
    public var rangeVals: [String]?
    public var values: [OSCQueryValue]?
    public var contents: [String: OSCQueryNode]?

    public init(
        fullPath: String,
        description: String? = nil,
        typeTag: String? = nil,
        access: Int? = nil,
        rangeMin: Double? = nil,
        rangeMax: Double? = nil,
        rangeVals: [String]? = nil,
        values: [OSCQueryValue]? = nil,
        contents: [String: OSCQueryNode]? = nil
    ) {
        self.fullPath = fullPath
        self.description = description
        self.typeTag = typeTag
        self.access = access
        self.rangeMin = rangeMin
        self.rangeMax = rangeMax
        self.rangeVals = rangeVals
        self.values = values
        self.contents = contents
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = ["FULL_PATH": fullPath]
        if let description { dict["DESCRIPTION"] = description }
        if let typeTag { dict["TYPE"] = typeTag }
        if let access { dict["ACCESS"] = access }
        if rangeMin != nil || rangeMax != nil || rangeVals != nil {
            var r: [String: Any] = [:]
            if let rangeMin { r["MIN"] = rangeMin }
            if let rangeMax { r["MAX"] = rangeMax }
            if let rangeVals { r["VALS"] = rangeVals }
            dict["RANGE"] = [r]
        }
        if let values {
            dict["VALUE"] = values.map(\.foundationValue)
        }
        if let contents, !contents.isEmpty {
            var map: [String: Any] = [:]
            for (k, v) in contents { map[k] = v.toDictionary() }
            dict["CONTENTS"] = map
        }
        return dict
    }

    public func lookup(path rawPath: String) -> OSCQueryNode? {
        let clean = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty { return self }
        let parts = clean.split(separator: "/").map(String.init)
        var current = self
        for part in parts {
            guard let next = current.contents?[part] else { return nil }
            current = next
        }
        return current
    }
}

public enum OSCQueryValue: Sendable, Equatable {
    case number(Double)
    case bool(Bool)
    case string(String)

    public var foundationValue: Any {
        switch self {
        case .number(let n): return n
        case .bool(let b): return b
        case .string(let s): return s
        }
    }
}

/// Snapshot of a single Krama parameter exposed in the OSCQuery tree.
public struct OSCQueryParamSnapshot: Sendable, Equatable {
    public var nodeName: String
    public var paramName: String
    public var summary: String
    public var kind: ParamSpec.Kind
    public var value: ParamValue?

    public init(nodeName: String, paramName: String, summary: String, kind: ParamSpec.Kind, value: ParamValue?) {
        self.nodeName = nodeName
        self.paramName = paramName
        self.summary = summary
        self.kind = kind
        self.value = value
    }
}

public enum OSCQueryTreeBuilder {
    /// Builds a standards-compliant OSCQuery 1.0 root tree from Krama's live graph parameters and macros.
    public static func buildRoot(
        params: [OSCQueryParamSnapshot],
        macros: [String: Double] = [:],
        bpm: Double = 120.0
    ) -> OSCQueryNode {
        var nodeGroups: [String: [String: OSCQueryNode]] = [:]
        for item in params {
            let fullPath = "/node/\(item.nodeName)/\(item.paramName)"
            let node: OSCQueryNode
            switch item.kind {
            case .number(let range):
                let cur: Double = { if case .float(let v)? = item.value { return v }; return range.lowerBound }()
                node = OSCQueryNode(
                    fullPath: fullPath,
                    description: item.summary,
                    typeTag: "f",
                    access: 3,
                    rangeMin: range.lowerBound,
                    rangeMax: range.upperBound,
                    values: [.number(cur)]
                )
            case .bool:
                let cur: Bool = (item.value == .bool(true))
                node = OSCQueryNode(
                    fullPath: fullPath,
                    description: item.summary,
                    typeTag: cur ? "T" : "F",
                    access: 3,
                    values: [.bool(cur)]
                )
            case .choice(let options):
                let cur: String = { if case .string(let s)? = item.value { return s }; return options.first ?? "" }()
                node = OSCQueryNode(
                    fullPath: fullPath,
                    description: item.summary,
                    typeTag: "s",
                    access: 3,
                    rangeVals: options,
                    values: [.string(cur)]
                )
            case .color, .text:
                let cur: String = { if case .string(let s)? = item.value { return s }; return "" }()
                node = OSCQueryNode(
                    fullPath: fullPath,
                    description: item.summary,
                    typeTag: "s",
                    access: 3,
                    values: [.string(cur)]
                )
            }
            nodeGroups[item.nodeName, default: [:]][item.paramName] = node
        }

        var rootContents: [String: OSCQueryNode] = [:]

        if !nodeGroups.isEmpty {
            var nodesMap: [String: OSCQueryNode] = [:]
            for (nodeName, children) in nodeGroups {
                nodesMap[nodeName] = OSCQueryNode(
                    fullPath: "/node/\(nodeName)",
                    description: "Krama node '\(nodeName)'",
                    contents: children
                )
            }
            rootContents["node"] = OSCQueryNode(fullPath: "/node", description: "Krama canvas nodes", contents: nodesMap)
        }

        if !macros.isEmpty {
            var macroMap: [String: OSCQueryNode] = [:]
            for (name, val) in macros {
                macroMap[name] = OSCQueryNode(
                    fullPath: "/macro/\(name)",
                    description: "Krama macro '\(name)'",
                    typeTag: "f",
                    access: 3,
                    rangeMin: 0,
                    rangeMax: 1,
                    values: [.number(val)]
                )
            }
            rootContents["macro"] = OSCQueryNode(fullPath: "/macro", description: "Krama virtual macros", contents: macroMap)
        }

        rootContents["time"] = OSCQueryNode(
            fullPath: "/time",
            description: "Krama master clock",
            contents: [
                "bpm": OSCQueryNode(
                    fullPath: "/time/bpm",
                    description: "Master tempo (BPM)",
                    typeTag: "f",
                    access: 3,
                    rangeMin: 20,
                    rangeMax: 300,
                    values: [.number(bpm)]
                )
            ]
        )

        return OSCQueryNode(fullPath: "/", description: "Krama Studio Parameter Tree", contents: rootContents)
    }

    public static func hostInfoJSON(name: String = "Krama", oscPort: UInt16, oscIP: String = "127.0.0.1") -> Data {
        let info: [String: Any] = [
            "NAME": name,
            "OSC_IP": oscIP,
            "OSC_PORT": Int(oscPort),
            "OSC_TRANSPORT": "UDP",
            "EXTENSIONS": [
                "ACCESS": true,
                "VALUE": true,
                "RANGE": true,
                "DESCRIPTION": true,
                "TYPE": true,
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

/// Lightweight HTTP/1.1 OSCQuery 1.0 server bound to `127.0.0.1` (default port 9001).
public final class OSCQueryServer: @unchecked Sendable {
    public let requestedPort: UInt16
    public private(set) var port: UInt16 = 0
    private let oscPortProvider: @Sendable () -> UInt16
    private let treeProvider: @Sendable () -> OSCQueryNode
    private let queue = DispatchQueue(label: "krama.oscquery.server")
    private let stateLock = OSAllocatedUnfairLock()
    private var listenSource: DispatchSourceRead?
    private var listenFD: Int32 = -1
    private var clients: [Int32: (source: DispatchSourceRead, buffer: Data)] = [:]

    public init(
        port: UInt16 = 9001,
        oscPortProvider: @escaping @Sendable () -> UInt16,
        treeProvider: @escaping @Sendable () -> OSCQueryNode
    ) {
        self.requestedPort = port
        self.oscPortProvider = oscPortProvider
        self.treeProvider = treeProvider
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        stateLock.withLock { listenFD >= 0 }
    }

    public func start() throws {
        stop()
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ConfigError(line: 0, message: "OSCQuery socket() failed") }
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
            throw ConfigError(line: 0, message: "OSCQuery cannot bind 127.0.0.1:\(requestedPort): \(reason)")
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &actualLen)
            }
        }
        self.port = UInt16(bigEndian: actual.sin_port)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptClient(listenFD: fd) }
        src.setCancelHandler { Darwin.close(fd) }
        stateLock.withLock {
            self.listenFD = fd
            self.listenSource = src
        }
        src.resume()
    }

    public func stop() {
        let src: DispatchSourceRead? = stateLock.withLock {
            let s = listenSource
            listenSource = nil
            listenFD = -1
            return s
        }
        src?.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            for (_, entry) in self.clients { entry.source.cancel() }
            self.clients.removeAll()
        }
        port = 0
    }

    private func acceptClient(listenFD: Int32) {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(listenFD, $0, &len)
            }
        }
        guard clientFD >= 0 else { return }
        var nosig: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        let src = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
        clients[clientFD] = (src, Data())
        src.setEventHandler { [weak self] in self?.readClient(clientFD) }
        src.setCancelHandler { Darwin.close(clientFD) }
        src.resume()
    }

    private func readClient(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else {
            clients.removeValue(forKey: fd)?.source.cancel()
            return
        }
        guard var entry = clients[fd] else { return }
        entry.buffer.append(contentsOf: buf[0..<n])
        clients[fd] = entry

        guard let range = entry.buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if entry.buffer.count > 65536 {
                clients.removeValue(forKey: fd)?.source.cancel()
            }
            return
        }
        let headerText = String(decoding: entry.buffer[..<range.lowerBound], as: UTF8.self)
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let rawTarget = parts.count >= 2 ? String(parts[1]) : "/"
        let response = makeHTTPResponse(forTarget: rawTarget)
        response.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.send(fd, base, response.count, 0)
            }
        }
        clients.removeValue(forKey: fd)?.source.cancel()
    }

    /// Pure request handler (unit-testable without sockets).
    public func makeHTTPResponse(forTarget target: String) -> Data {
        let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let pathPart = (split.first.map(String.init) ?? "/").removingPercentEncoding ?? "/"
        let queryPart = split.count > 1 ? String(split[1]) : nil

        if queryPart == "HOST_INFO" {
            let body = OSCQueryTreeBuilder.hostInfoJSON(oscPort: oscPortProvider())
            return httpOK(body: body)
        }

        let root = treeProvider()
        guard let node = root.lookup(path: pathPart) else {
            return httpNotFound(message: "OSCQuery path '\(pathPart)' not found")
        }

        let dict = node.toDictionary()
        let payloadObj: Any
        if let q = queryPart, !q.isEmpty {
            let key = q.uppercased()
            if let field = dict[key] {
                payloadObj = [key: field]
            } else {
                payloadObj = [:]
            }
        } else {
            payloadObj = dict
        }

        let body = (try? JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys])) ?? Data("{}".utf8)
        return httpOK(body: body)
    }

    private func httpOK(body: Data) -> Data {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    private func httpNotFound(message: String) -> Data {
        let body = Data("{\"error\":\"\(message)\"}".utf8)
        let head = "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

/// Client browser for inspecting external OSCQuery servers (TouchDesigner, Chataigne, VDMX, Max/MSP, etc.).
public enum OSCQueryClient {
    public struct HostInfo: Sendable, Equatable {
        public var name: String
        public var oscIP: String
        public var oscPort: UInt16
        public var transport: String
    }

    public static func fetchRawTree(baseURL rawURL: String, timeout: TimeInterval = 5.0) throws -> Data {
        let clean = rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://") ? rawURL : "http://\(rawURL)"
        guard let url = URL(string: clean) else {
            throw ConfigError(line: 0, message: "invalid OSCQuery URL '\(rawURL)'")
        }
        return try syncGET(url: url, timeout: timeout)
    }

    public static func fetchHostInfo(baseURL rawURL: String, timeout: TimeInterval = 5.0) throws -> HostInfo {
        let clean = rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://") ? rawURL : "http://\(rawURL)"
        let trimmed = clean.hasSuffix("/") ? String(clean.dropLast()) : clean
        guard let url = URL(string: "\(trimmed)/?HOST_INFO") else {
            throw ConfigError(line: 0, message: "invalid OSCQuery URL '\(rawURL)'")
        }
        let data = try syncGET(url: url, timeout: timeout)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigError(line: 0, message: "OSCQuery HOST_INFO was not a JSON object")
        }
        let name = (obj["NAME"] as? String) ?? "Remote"
        let oscIP = (obj["OSC_IP"] as? String) ?? (URL(string: clean)?.host ?? "127.0.0.1")
        let oscPort = UInt16(clamping: (obj["OSC_PORT"] as? Int) ?? 0)
        let transport = (obj["OSC_TRANSPORT"] as? String) ?? "UDP"
        return HostInfo(name: name, oscIP: oscIP, oscPort: oscPort, transport: transport)
    }

    private static func syncGET(url: URL, timeout: TimeInterval) throws -> Data {
        do {
            return try SyncHTTP.get(url: url, accept: "application/json", timeout: timeout)
        } catch {
            throw ConfigError(line: 0, message: "OSCQuery \(error.localizedDescription)")
        }
    }
}
