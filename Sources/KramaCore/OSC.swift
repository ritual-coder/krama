import Darwin
import Foundation
import Network
import os

/// OSC messages (opensoundcontrol.org 1.0): read one packet, write one message.
public enum OSC {
    /// Every message in a packet (bundles opened, nested ones too) with its first number:
    /// float, int, double, int64, or true/false as 1/0. Messages with no number are left out.
    public static func messages(_ data: Data) -> [(address: String, value: Double)] {
        var out: [(String, Double)] = []
        read(Array(data), into: &out, depth: 0)
        return out
    }

    /// Like `messages`, plus bare OSC trigger messages with empty `,` tags (reported as `1.0`).
    public static func triggers(_ data: Data) -> [(address: String, value: Double)] {
        var out: [(String, Double)] = []
        read(Array(data), into: &out, depth: 0, includeBareTriggers: true)
        return out
    }

    private static func read(_ bytes: [UInt8], into out: inout [(String, Double)], depth: Int, includeBareTriggers: Bool = false) {
        var at = 0
        guard depth < 8, let head = string(bytes, &at) else { return }
        if head == "#bundle" {
            at += 8  // time tag: values are used when they arrive
            while at + 4 <= bytes.count {
                let size = Int(UInt32(bigEndian: word(bytes, at)))
                at += 4
                guard size > 0, at + size <= bytes.count else { return }
                read(Array(bytes[at..<at + size]), into: &out, depth: depth + 1, includeBareTriggers: includeBareTriggers)
                at += size
            }
            return
        }
        guard head.hasPrefix("/"), let tags = string(bytes, &at), tags.hasPrefix(",") else { return }
        if includeBareTriggers && tags == "," {
            out.append((head, 1.0))
            return
        }
        for tag in tags.dropFirst() {
            switch tag {
            case "f": guard at + 4 <= bytes.count else { return }
                let val = Double(Float(bitPattern: UInt32(bigEndian: word(bytes, at))))
                guard val.isFinite else { return }
                out.append((head, val)); return
            case "i": guard at + 4 <= bytes.count else { return }
                out.append((head, Double(Int32(bitPattern: UInt32(bigEndian: word(bytes, at)))))); return
            case "d", "h": guard at + 8 <= bytes.count else { return }
                let bits = UInt64(word(bytes, at).bigEndian) << 32 | UInt64(word(bytes, at + 4).bigEndian)
                let val = tag == "d" ? Double(bitPattern: bits) : Double(Int64(bitPattern: bits))
                guard val.isFinite else { return }
                out.append((head, val)); return
            case "T": out.append((head, 1)); return
            case "F": out.append((head, 0)); return
            case "s", "S": guard string(bytes, &at) != nil else { return }  // skip text before the number
            case "N", "I": continue  // no data
            default: return  // blobs and the rest: stop at the first we do not read
            }
        }
    }

    /// A 4-byte word as stored (big-endian bytes in a UInt32, not yet swapped).
    private static func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        bytes[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }

    /// A NUL-ended string padded to 4 bytes; moves `at` past it.
    private static func string(_ bytes: [UInt8], _ at: inout Int) -> String? {
        guard at < bytes.count, let end = bytes[at...].firstIndex(of: 0) else { return nil }
        let text = String(decoding: bytes[at..<end], as: UTF8.self)
        at = (end + 4) & ~3
        return text
    }

    /// One message: `address` with one float.
    public static func message(_ address: String, _ value: Float) -> Data {
        let bits = value.bitPattern.bigEndian
        return Data(padded(address) + padded(",f") + withUnsafeBytes(of: bits) { Array($0) })
    }

    /// One message: `address` with one 32-bit signed integer.
    public static func message(_ address: String, int value: Int32) -> Data {
        let bits = UInt32(bitPattern: value).bigEndian
        return Data(padded(address) + padded(",i") + withUnsafeBytes(of: bits) { Array($0) })
    }

    /// One message: `address` with an OSC True (`,T`) or False (`,F`) tag.
    public static func message(_ address: String, bool value: Bool) -> Data {
        Data(padded(address) + padded(value ? ",T" : ",F"))
    }

    /// One bare trigger message (`address` with empty `,` type tag).
    public static func trigger(_ address: String) -> Data {
        Data(padded(address) + padded(","))
    }

    private static func padded(_ s: String) -> [UInt8] {
        var b = Array(s.utf8) + [0]
        while b.count % 4 != 0 { b.append(0) }
        return b
    }
}

/// UDP OSC sender built on Apple `Network.framework` (`NWConnection`) for Patchbay `osc-out` nodes.
public final class OSCSender: @unchecked Sendable {
    public enum ValueType: String, CaseIterable, Sendable {
        case float, int, bool, trigger
    }

    private struct State {
        var host: String = ""
        var port: UInt16 = 0
        var connection: NWConnection?
        var packetsSent: UInt64 = 0
    }

    private let queue = DispatchQueue(label: "krama.osc.out", qos: .userInteractive)
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    deinit {
        close()
    }

    public var packetsSent: UInt64 {
        state.withLock { $0.packetsSent }
    }

    public func close() {
        let conn: NWConnection? = state.withLock { s in
            let old = s.connection
            s.connection = nil
            s.host = ""
            s.port = 0
            return old
        }
        conn?.cancel()
    }

    public func send(address rawAddress: String, value: Double, type: ValueType = .float, host rawHost: String, port: UInt16) {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let trimmedAddr = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let addr = trimmedAddr.isEmpty ? "/krama/out" : (trimmedAddr.hasPrefix("/") ? trimmedAddr : "/\(trimmedAddr)")

        let packet: Data
        switch type {
        case .float:
            let f = value.isFinite ? Float(value) : 0
            packet = OSC.message(addr, f)
        case .int:
            let clamped = value.isFinite ? min(max(value.rounded(), Double(Int32.min)), Double(Int32.max)) : 0
            packet = OSC.message(addr, int: Int32(clamped))
        case .bool:
            packet = OSC.message(addr, bool: value >= 0.5)
        case .trigger:
            packet = OSC.trigger(addr)
        }

        let (conn, oldConn): (NWConnection, NWConnection?) = state.withLock { s in
            if let existing = s.connection, s.host == host, s.port == port {
                s.packetsSent &+= 1
                return (existing, nil)
            }
            let old = s.connection
            let next = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
            next.start(queue: queue)
            s.connection = next
            s.host = host
            s.port = port
            s.packetsSent &+= 1
            return (next, old)
        }
        oldConn?.cancel()
        conn.send(content: packet, completion: .contentProcessed { _ in })
    }
}

/// OSC over UDP on this Mac only (127.0.0.1): messages arriving at `inPort` are kept at
/// `/osc<address>` (KRAMA_SPEC.md section 6.5); `send` goes to `outPort`. Packets arrive on
/// a background queue; the values sit behind a lock, read from the main thread each frame.
///
/// shortcut: UDP only and loopback only; add TCP and other devices when a setup needs them.
public final class OSCLink: @unchecked Sendable {
    private struct State {
        var values: [String: Double] = [:]
        var moved: [String: Date] = [:]
        var triggerEvents: [(address: String, value: Double)] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let socket: Int32
    private let reader: DispatchSourceRead
    public let inPort: UInt16
    /// Where `send` goes; can change while listening.
    public var outPort: UInt16

    public init(inPort: UInt16, outPort: UInt16) throws {
        self.inPort = inPort; self.outPort = outPort
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw ConfigError(line: 0, message: "OSC could not open a socket: \(String(cString: strerror(errno)))") }
        var address = Self.loopback(inPort)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } }
        guard bound == 0 else {
            let why = errno == EADDRINUSE ? "is used by another app; choose another in Settings" : String(cString: strerror(errno))
            close(fd)
            throw ConfigError(line: 0, message: "OSC port \(inPort) \(why)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        socket = fd
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "krama.osc"))
        reader.setEventHandler { [weak self] in self?.drain() }
        reader.setCancelHandler { close(fd) }
        reader.resume()
    }

    deinit { reader.cancel() }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recv(socket, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            let received = OSC.messages(Data(buffer[..<count]))
            let arrivedTriggers = OSC.triggers(Data(buffer[..<count]))
            guard !received.isEmpty || !arrivedTriggers.isEmpty else { continue }
            let now = Date()
            state.withLock { s in
                for (address, value) in received {
                    let key = "/osc" + address
                    guard s.values[key] != nil || s.values.count < 4096 else { continue }
                    // Apps like TouchDesigner resend unchanged values every frame: only changes are moves.
                    if s.values[key] != value { s.moved[key] = now }
                    s.values[key] = value
                }
                for (address, value) in arrivedTriggers where address.hasPrefix("/krama/") {
                    s.triggerEvents.append((address, value))
                }
            }
        }
    }

    /// Send `address` (like `/td/fader1`) with one float to 127.0.0.1:`outPort`.
    public func send(_ address: String, _ value: Float) {
        let data = OSC.message(address, value)
        var to = Self.loopback(outPort)
        _ = data.withUnsafeBytes { bytes in withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(socket, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        } } }
    }

    /// The last value at a `/osc/...` address, or nil if none has arrived.
    public func value(_ address: String) -> Double? { state.withLock { $0.values[address] } }

    /// Every address whose value has changed, most recent first.
    public var moved: [String] { state.withLock { s in s.moved.sorted { $0.value > $1.value }.map(\.key) } }

    /// When each address last changed value, for Learn.
    public var changes: [String: Date] { state.withLock { $0.moved } }

    /// Drain incoming `/krama/...` command triggers (such as `/krama/cue/next`) arrived since the last check.
    public func drainTriggers() -> [(address: String, value: Double)] {
        state.withLock { s in
            let out = s.triggerEvents
            s.triggerEvents.removeAll()
            return out
        }
    }
}
