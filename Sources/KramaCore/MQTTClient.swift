import Foundation
import Network
import os

/// Pure Swift MQTT 3.1.1 client with wildcard topic matching (`+` and `#`) that feeds
/// live numeric / JSON payloads straight onto the Krama parameter Bus under `/mqtt/<topic>`
/// (`KRAMA_SPEC.md` §8.2, Phase 10 item 6).
public enum MQTTCodec {
    public struct IncomingPublish: Sendable, Equatable {
        public var topic: String
        public var payload: Data
        public var qos: UInt8
        public var packetID: UInt16?
    }

    /// Standard MQTT topic wildcard matcher supporting single-level (`+`) and multi-level (`#`) wildcards.
    public static func topicMatches(filter: String, topic: String) -> Bool {
        if filter == "#" { return !topic.hasPrefix("$") }
        let fParts = filter.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let tParts = topic.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if topic.hasPrefix("$") && (fParts.first == "+" || fParts.first == "#") { return false }

        var i = 0
        while i < fParts.count {
            let f = fParts[i]
            if f == "#" { return i == fParts.count - 1 }
            guard i < tParts.count else { return false }
            if f != "+" && f != tParts[i] { return false }
            i += 1
        }
        return i == tParts.count
    }

    /// Encodes an MQTT 3.1.1 CONNECT packet.
    public static func encodeConnect(clientID: String, keepAlive: UInt16 = 30, username: String? = nil, password: String? = nil) -> Data {
        var variable = Data()
        appendMQTTString("MQTT", to: &variable)
        variable.append(0x04) // Protocol Level 4 (MQTT 3.1.1)
        var flags: UInt8 = 0x02 // Clean Session
        if username != nil { flags |= 0x80 }
        if password != nil { flags |= 0x40 }
        variable.append(flags)
        variable.append(UInt8((keepAlive >> 8) & 0xFF))
        variable.append(UInt8(keepAlive & 0xFF))

        var payload = Data()
        appendMQTTString(clientID, to: &payload)
        if let username { appendMQTTString(username, to: &payload) }
        if let password { appendMQTTString(password, to: &payload) }

        return frame(packetTypeAndFlags: 0x10, body: variable + payload)
    }

    /// Encodes an MQTT 3.1.1 SUBSCRIBE packet for one topic filter (QoS 0).
    public static func encodeSubscribe(packetID: UInt16, filter: String, qos: UInt8 = 0) -> Data {
        var body = Data([UInt8((packetID >> 8) & 0xFF), UInt8(packetID & 0xFF)])
        appendMQTTString(filter, to: &body)
        body.append(min(qos, 1))
        return frame(packetTypeAndFlags: 0x82, body: body)
    }

    /// Encodes an MQTT 3.1.1 PUBLISH packet (QoS 0).
    public static func encodePublish(topic: String, payload: Data, retain: Bool = false) -> Data {
        var body = Data()
        appendMQTTString(topic, to: &body)
        body.append(payload)
        return frame(packetTypeAndFlags: retain ? 0x31 : 0x30, body: body)
    }

    public static func encodePingReq() -> Data { Data([0xC0, 0x00]) }
    public static func encodeDisconnect() -> Data { Data([0xE0, 0x00]) }

    /// Extracts one complete MQTT packet from `buffer`, advancing it when a full packet is present.
    public static func popPacket(from buffer: inout Data) -> (header: UInt8, body: Data)? {
        guard buffer.count >= 2 else { return nil }
        let header = buffer[buffer.startIndex]
        var multiplier = 1
        var remainingLength = 0
        var offset = 1
        while offset < buffer.count && offset <= 4 {
            let encodedByte = Int(buffer[buffer.index(buffer.startIndex, offsetBy: offset)])
            remainingLength += (encodedByte & 0x7F) * multiplier
            offset += 1
            if (encodedByte & 0x80) == 0 { break }
            multiplier *= 128
        }
        // Still waiting for remaining-length continuation bytes
        if offset == buffer.count && (buffer[buffer.index(buffer.startIndex, offsetBy: offset - 1)] & 0x80) != 0 {
            return nil
        }
        let total = offset + remainingLength
        guard buffer.count >= total else { return nil }
        let start = buffer.index(buffer.startIndex, offsetBy: offset)
        let end = buffer.index(buffer.startIndex, offsetBy: total)
        let body = Data(buffer[start..<end])
        buffer.removeSubrange(buffer.startIndex..<end)
        return (header, body)
    }

    /// Parses a PUBLISH packet (`header >> 4 == 3`).
    public static func decodePublish(header: UInt8, body: Data) -> IncomingPublish? {
        guard (header >> 4) == 3, body.count >= 2 else { return nil }
        let qos = (header >> 1) & 0x03
        let topicLen = Int(body[body.startIndex]) << 8 | Int(body[body.index(after: body.startIndex)])
        var cursor = 2
        guard cursor + topicLen <= body.count else { return nil }
        let topicStart = body.index(body.startIndex, offsetBy: cursor)
        let topicEnd = body.index(topicStart, offsetBy: topicLen)
        let topic = String(decoding: body[topicStart..<topicEnd], as: UTF8.self)
        cursor += topicLen
        var packetID: UInt16?
        if qos > 0 {
            guard cursor + 2 <= body.count else { return nil }
            let hi = UInt16(body[body.index(body.startIndex, offsetBy: cursor)])
            let lo = UInt16(body[body.index(body.startIndex, offsetBy: cursor + 1)])
            packetID = (hi << 8) | lo
            cursor += 2
        }
        let payloadStart = body.index(body.startIndex, offsetBy: cursor)
        return IncomingPublish(topic: topic, payload: Data(body[payloadStart...]), qos: qos, packetID: packetID)
    }

    /// Parses an MQTT payload into one or more `(busAddress, value)` entries:
    /// - Plain number (`"0.75"` / `"true"` / `"false"`) -> `/mqtt/<topic>`
    /// - Flat JSON object (`{"temp": 22.5, "active": true}`) -> `/mqtt/<topic>/temp`, `/mqtt/<topic>/active`
    public static func extractBusValues(topic: String, payload: Data) -> [(address: String, value: Double)] {
        let cleanTopic = topic.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanTopic.isEmpty else { return [] }
        let text = String(decoding: payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Double(text), n.isFinite {
            return [("/mqtt/\(cleanTopic)", n)]
        }
        let lower = text.lowercased()
        if lower == "true" || lower == "on" { return [("/mqtt/\(cleanTopic)", 1.0)] }
        if lower == "false" || lower == "off" { return [("/mqtt/\(cleanTopic)", 0.0)] }

        if text.hasPrefix("{"),
           let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            var out: [(String, Double)] = []
            for key in obj.keys.sorted() {
                if let n = obj[key] as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() {
                        out.append(("/mqtt/\(cleanTopic)/\(key)", n.boolValue ? 1.0 : 0.0))
                    } else if n.doubleValue.isFinite {
                        out.append(("/mqtt/\(cleanTopic)/\(key)", n.doubleValue))
                    }
                }
            }
            return out
        }
        return []
    }

    private static func appendMQTTString(_ s: String, to data: inout Data) {
        let bytes = Array(s.utf8)
        data.append(UInt8((bytes.count >> 8) & 0xFF))
        data.append(UInt8(bytes.count & 0xFF))
        data.append(contentsOf: bytes)
    }

    private static func frame(packetTypeAndFlags: UInt8, body: Data) -> Data {
        var out = Data([packetTypeAndFlags])
        var x = body.count
        repeat {
            var encoded = UInt8(x & 0x7F)
            x >>= 7
            if x > 0 { encoded |= 0x80 }
            out.append(encoded)
        } while x > 0
        out.append(body)
        return out
    }
}

/// Live MQTT 3.1.1 TCP client feeding subscribed topics onto the Krama Bus (`/mqtt/...`).
public final class MQTTBusClient: @unchecked Sendable {
    /// Maximum distinct Bus topic keys retained so wildcard `#` subscriptions cannot grow unboundedly.
    public static let maxTrackedTopics = 10_000

    private struct State {
        var host: String = ""
        var port: UInt16 = 1883
        var connected: Bool = false
        var statusText: String = "Disconnected"
        var subscriptions: [String] = []
        var values: [String: Double] = [:]
        var recentTopics: [String] = []
        var nextPacketID: UInt16 = 1
        var rxBuffer = Data()
        var connection: NWConnection?
        var pingTimer: DispatchSourceTimer?
    }

    private let queue = DispatchQueue(label: "krama.mqtt.client")
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    deinit {
        disconnect()
    }

    public var isConnected: Bool { state.withLock { $0.connected } }
    public var status: String { state.withLock { $0.statusText } }
    public var subscriptions: [String] { state.withLock { $0.subscriptions } }
    public var recentTopics: [String] { state.withLock { $0.recentTopics } }
    public var allValues: [String: Double] { state.withLock { $0.values } }

    public func value(_ busAddress: String) -> Double? {
        state.withLock { $0.values[busAddress] }
    }

    /// Injects a synthetic or received payload directly into the Bus table (also useful for testing/offline scripts).
    public func ingest(topic: String, payload: Data) {
        let pairs = MQTTCodec.extractBusValues(topic: topic, payload: payload)
        guard !pairs.isEmpty else { return }
        state.withLock { s in
            for (addr, val) in pairs {
                if s.values[addr] == nil && s.values.count >= Self.maxTrackedTopics { continue }
                s.values[addr] = val
                if !s.recentTopics.contains(addr) {
                    s.recentTopics.insert(addr, at: 0)
                    if s.recentTopics.count > 16 { s.recentTopics.removeLast() }
                }
            }
        }
    }

    public func connect(host rawHost: String, port: UInt16 = 1883, clientID: String = "krama-\(Int.random(in: 1000...9999))",
                        username: String? = nil, password: String? = nil) {
        disconnect()
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            state.withLock { $0.statusText = "Invalid broker host/port" }
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        state.withLock { s in
            s.host = host
            s.port = port
            s.connection = conn
            s.statusText = "Connecting to \(host):\(port)…"
            s.rxBuffer = Data()
        }

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                let pkt = MQTTCodec.encodeConnect(clientID: clientID, keepAlive: 30, username: username, password: password)
                conn.send(content: pkt, completion: .contentProcessed { _ in })
                self.receiveLoop(conn)
                self.startKeepAlive(conn)
            case .failed(let err):
                self.state.withLock { s in
                    s.connected = false
                    s.statusText = "Failed: \(err.localizedDescription)"
                }
            case .cancelled:
                self.state.withLock { s in
                    s.connected = false
                    s.statusText = "Disconnected"
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func disconnect() {
        let (conn, timer): (NWConnection?, DispatchSourceTimer?) = state.withLock { s in
            let c = s.connection
            let t = s.pingTimer
            s.connection = nil
            s.pingTimer = nil
            s.connected = false
            s.statusText = "Disconnected"
            return (c, t)
        }
        timer?.cancel()
        if let conn {
            conn.send(content: MQTTCodec.encodeDisconnect(), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    public func subscribe(filter rawFilter: String) {
        let filter = rawFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else { return }
        let (conn, pid): (NWConnection?, UInt16) = state.withLock { s in
            if !s.subscriptions.contains(filter) { s.subscriptions.append(filter) }
            let id = s.nextPacketID
            s.nextPacketID = s.nextPacketID == UInt16.max ? 1 : (s.nextPacketID + 1)
            return (s.connected ? s.connection : nil, id)
        }
        if let conn {
            conn.send(content: MQTTCodec.encodeSubscribe(packetID: pid, filter: filter), completion: .contentProcessed { _ in })
        }
    }

    public func publish(topic: String, message: String, retain: Bool = false) {
        let conn = state.withLock { $0.connected ? $0.connection : nil }
        let data = Data(message.utf8)
        ingest(topic: topic, payload: data)
        if let conn {
            conn.send(content: MQTTCodec.encodePublish(topic: topic, payload: data, retain: retain), completion: .contentProcessed { _ in })
        }
    }

    private func startKeepAlive(_ conn: NWConnection) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self, self.isConnected else { return }
            conn.send(content: MQTTCodec.encodePingReq(), completion: .contentProcessed { _ in })
        }
        state.withLock { $0.pingTimer?.cancel(); $0.pingTimer = timer }
        timer.resume()
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handleIncomingBytes(data, conn: conn)
            }
            if isComplete || error != nil {
                self.state.withLock { s in
                    s.connected = false
                    if let error { s.statusText = "Closed: \(error.localizedDescription)" }
                }
                return
            }
            self.receiveLoop(conn)
        }
    }

    private func handleIncomingBytes(_ data: Data, conn: NWConnection) {
        let packets: [(UInt8, Data)] = state.withLock { s in
            var out: [(UInt8, Data)] = []
            s.rxBuffer.append(data)
            while let pkt = MQTTCodec.popPacket(from: &s.rxBuffer) {
                out.append(pkt)
            }
            return out
        }
        for (header, body) in packets {
            let type = header >> 4
            switch type {
            case 2: // CONNACK
                let returnCode = body.count >= 2 ? body[body.index(after: body.startIndex)] : 1
                if returnCode == 0 {
                    let pendingSubs: [(String, UInt16)] = state.withLock { s in
                        s.connected = true
                        s.statusText = "Connected to \(s.host):\(s.port)"
                        return s.subscriptions.map { sub in
                            let pid = s.nextPacketID
                            s.nextPacketID = s.nextPacketID == UInt16.max ? 1 : (s.nextPacketID + 1)
                            return (sub, pid)
                        }
                    }
                    for (sub, pid) in pendingSubs {
                        conn.send(content: MQTTCodec.encodeSubscribe(packetID: pid, filter: sub), completion: .contentProcessed { _ in })
                    }
                } else {
                    state.withLock { s in
                        s.connected = false
                        s.statusText = "Broker refused connection (code \(returnCode))"
                    }
                }
            case 3: // PUBLISH
                if let pub = MQTTCodec.decodePublish(header: header, body: body) {
                    let matchesAny = state.withLock { s in
                        s.subscriptions.isEmpty || s.subscriptions.contains { MQTTCodec.topicMatches(filter: $0, topic: pub.topic) }
                    }
                    if matchesAny {
                        ingest(topic: pub.topic, payload: pub.payload)
                    }
                }
            default:
                break
            }
        }
    }
}
