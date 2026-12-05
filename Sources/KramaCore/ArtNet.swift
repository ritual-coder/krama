import Foundation
import Network
import os

/// Art-Net 4 (`OpDmx` / `0x5000`) packet encoder/decoder: 18-byte header + 512 DMX512 channels over UDP.
public enum ArtNet {
    public static let defaultPort: UInt16 = 6454
    public static let headerSize = 18
    public static let universeSize = 512
    public static let packetSize = headerSize + universeSize // 530 bytes

    private static let magic: [UInt8] = [0x41, 0x72, 0x74, 0x2D, 0x4E, 0x65, 0x74, 0x00] // "Art-Net\0"

    /// Encodes an Art-Net `OpDmx` (`0x5000`) packet with an 18-byte header and 512 DMX channels.
    public static func dmxPacket(
        channels: [UInt8],
        universe: Int = 0,
        subnet: Int = 0,
        net: Int = 0,
        sequence: UInt8 = 0,
        physical: UInt8 = 0
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: packetSize)
        // 0..7: "Art-Net\0"
        for i in 0..<8 { bytes[i] = magic[i] }
        // 8..9: OpCode 0x5000 (little-endian)
        bytes[8] = 0x00
        bytes[9] = 0x50
        // 10..11: ProtVer 14 (big-endian)
        bytes[10] = 0x00
        bytes[11] = 14
        // 12: Sequence (0 disables reordering, 1..255 wraps)
        bytes[12] = sequence
        // 13: Physical input port
        bytes[13] = physical
        // 14..15: Port-Address (little-endian: SubUni = (subnet<<4)|universe, Net = net & 0x7F)
        let u = UInt8(min(max(universe, 0), 15))
        let s = UInt8(min(max(subnet, 0), 15))
        let n = UInt8(min(max(net, 0), 127))
        bytes[14] = (s << 4) | u
        bytes[15] = n
        // 16..17: DMX payload length = 512 (big-endian)
        bytes[16] = UInt8((universeSize >> 8) & 0xFF)
        bytes[17] = UInt8(universeSize & 0xFF)
        // 18..529: 512 DMX channels
        let copyCount = min(channels.count, universeSize)
        for i in 0..<copyCount {
            bytes[headerSize + i] = channels[i]
        }
        return Data(bytes)
    }

    /// Parses an Art-Net `OpDmx` packet, returning its addressing and DMX channel payload.
    public static func parseDMXPacket(_ data: Data) -> (net: Int, subnet: Int, universe: Int, sequence: UInt8, channels: [UInt8])? {
        let bytes = Array(data)
        guard bytes.count >= headerSize + 2 else { return nil }
        for i in 0..<8 where bytes[i] != magic[i] { return nil }
        let opCode = UInt16(bytes[8]) | (UInt16(bytes[9]) << 8)
        guard opCode == 0x5000 else { return nil }
        let protVer = (UInt16(bytes[10]) << 8) | UInt16(bytes[11])
        guard protVer >= 14 else { return nil }
        let seq = bytes[12]
        let subUni = bytes[14]
        let net = Int(bytes[15] & 0x7F)
        let subnet = Int((subUni >> 4) & 0x0F)
        let universe = Int(subUni & 0x0F)
        let length = Int((UInt16(bytes[16]) << 8) | UInt16(bytes[17]))
        guard length >= 2, length <= universeSize, bytes.count >= headerSize + length else { return nil }
        return (net, subnet, universe, seq, Array(bytes[headerSize..<(headerSize + length)]))
    }
}

/// UDP Art-Net sender built on Apple `Network.framework` (`NWConnection`) for Patchbay `dmx` nodes.
public final class ArtNetSender: @unchecked Sendable {
    private struct State {
        var host: String = ""
        var port: UInt16 = 0
        var connection: NWConnection?
        var sequence: UInt8 = 1
        var packetsSent: UInt64 = 0
    }

    private let queue = DispatchQueue(label: "krama.artnet.out", qos: .userInteractive)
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

    public func send(
        channels: [UInt8],
        universe: Int,
        subnet: Int,
        net: Int,
        host rawHost: String,
        port: UInt16 = ArtNet.defaultPort
    ) {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else { return }

        let (conn, oldConn, seq): (NWConnection, NWConnection?, UInt8) = state.withLock { s in
            let seqNow = s.sequence
            s.sequence = seqNow == 255 ? 1 : (seqNow &+ 1)
            s.packetsSent &+= 1
            if let existing = s.connection, s.host == host, s.port == port {
                return (existing, nil, seqNow)
            }
            let old = s.connection
            let next = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
            next.start(queue: queue)
            s.connection = next
            s.host = host
            s.port = port
            return (next, old, seqNow)
        }
        oldConn?.cancel()

        let packet = ArtNet.dmxPacket(
            channels: channels,
            universe: universe,
            subnet: subnet,
            net: net,
            sequence: seq
        )
        conn.send(content: packet, completion: .contentProcessed { _ in })
    }
}
