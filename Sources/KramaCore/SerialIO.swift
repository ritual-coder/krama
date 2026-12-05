import Darwin
import Foundation
import os

/// Phase 10 Serial & Firmata Hardware Bus Source (`KRAMA_SPEC.md` §8.2, §8.3, Phase 10 item 6):
/// - Auto-detects `/dev/cu.usbmodem*` and `/dev/cu.usbserial*` on macOS.
/// - Parses line-based **JSON** (`{"pot": 0.42}`), **CSV** (`0.25,0.75`), and binary **Firmata**
///   (14-bit analog `0xE0|ch`, digital port `0x90|port`) directly onto the Krama Bus under `/serial/<port>/<channel>`.
/// - Enforces explicit confirmation (`confirm == true`) before writing commands out to hardware.
public enum SerialParser {
    public enum Mode: String, CaseIterable, Sendable, Codable {
        case auto
        case json
        case csv
        case firmata
    }

    /// Short clean bus identifier for a `/dev/cu.usbmodem14101` path -> `"usbmodem14101"`.
    public static func portSlug(for path: String) -> String {
        let base = URL(fileURLWithPath: path).lastPathComponent
        let stripped = base.hasPrefix("cu.") ? String(base.dropFirst(3)) : base
        let clean = stripped.lowercased().map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
        return String(clean)
    }

    /// Auto-detects connected USB serial devices (`/dev/cu.usbmodem*` and `/dev/cu.usbserial*`).
    public static func discoverPorts(devDirectory: String = "/dev") -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: devDirectory) else { return [] }
        return entries
            .filter { $0.hasPrefix("cu.usbmodem") || $0.hasPrefix("cu.usbserial") }
            .sorted()
            .map { "\(devDirectory)/\($0)" }
    }

    /// Parses one text line (JSON object, `key=value`, or CSV numbers) into `(channel, value)` pairs.
    public static func parseTextLine(_ rawLine: String, mode: Mode = .auto) -> [(channel: String, value: Double)] {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return [] }

        // 1. JSON object line: `{"knob": 0.5, "btn": true}`
        if (mode == .auto || mode == .json), line.hasPrefix("{"),
           let data = line.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var out: [(String, Double)] = []
            for key in obj.keys.sorted() {
                if let n = obj[key] as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() {
                        out.append((key, n.boolValue ? 1.0 : 0.0))
                    } else if n.doubleValue.isFinite {
                        out.append((key, n.doubleValue))
                    }
                }
            }
            return out
        }

        // 2. CSV or single value: `0.25, 0.75, 1.0` or `pot=0.42,btn=1`
        if mode == .auto || mode == .csv {
            let tokens = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var out: [(String, Double)] = []
            for (idx, tok) in tokens.enumerated() {
                if let eq = tok.firstIndex(of: "=") {
                    let key = String(tok[..<eq]).trimmingCharacters(in: .whitespaces)
                    let valStr = String(tok[tok.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty, let v = Double(valStr), v.isFinite {
                        out.append((key, v))
                    }
                } else if let v = Double(tok), v.isFinite {
                    out.append(("ch\(idx)", v))
                }
            }
            return out
        }
        return []
    }

    /// Parses binary **Firmata** MIDI-style messages from a byte buffer, consuming complete 3-byte
    /// analog (`0xE0..0xEF`, 14-bit `0...1023` -> `0...1`) and digital port (`0x90..0x9F`, 8 bits `d0..d7`) frames.
    public static func parseFirmataBytes(_ buffer: inout [UInt8]) -> [(channel: String, value: Double)] {
        var out: [(String, Double)] = []
        var i = 0
        while i < buffer.count {
            let b = buffer[i]
            if b >= 0xE0 && b <= 0xEF {
                // Analog I/O message: 3 bytes (status, lsb, msb)
                guard i + 2 < buffer.count else { break }
                let ch = Int(b & 0x0F)
                let lsb = Int(buffer[i + 1] & 0x7F)
                let msb = Int(buffer[i + 2] & 0x7F)
                let raw = (msb << 7) | lsb
                let normalized = min(max(Double(raw) / 1023.0, 0.0), 1.0)
                out.append(("a\(ch)", normalized))
                i += 3
            } else if b >= 0x90 && b <= 0x9F {
                // Digital I/O port message: 3 bytes (status, lsb bits 0..6, msb bit 7)
                guard i + 2 < buffer.count else { break }
                let port = Int(b & 0x0F)
                let mask = Int(buffer[i + 1] & 0x7F) | (Int(buffer[i + 2] & 0x01) << 7)
                for bit in 0..<8 {
                    let pin = port * 8 + bit
                    let high = ((mask >> bit) & 1) != 0
                    out.append(("d\(pin)", high ? 1.0 : 0.0))
                }
                i += 3
            } else if b == 0xF0 {
                // SysEx frame: skip until 0xF7
                if let end = buffer[i...].firstIndex(of: 0xF7) {
                    i = end + 1
                } else {
                    break // incomplete SysEx
                }
            } else {
                i += 1
            }
        }
        if i > 0 {
            buffer.removeFirst(i)
        }
        return out
    }

    /// Encodes a Firmata 14-bit analog write (`0xE0 | pin`, LSB, MSB) for a 0...1 value.
    public static func encodeFirmataAnalogWrite(pin: Int, unitValue: Double) -> Data {
        let clampedPin = UInt8(min(max(pin, 0), 15))
        let scaled = Int((min(max(unitValue, 0.0), 1.0) * 1023.0).rounded())
        return Data([0xE0 | clampedPin, UInt8(scaled & 0x7F), UInt8((scaled >> 7) & 0x7F)])
    }
}

/// Live macOS POSIX `termios` serial reader/writer feeding JSON, CSV, and Firmata channels onto `/serial/<port>/<ch>`.
public final class SerialBusSource: @unchecked Sendable {
    private struct PortSession {
        var path: String
        var slug: String
        var baud: Int
        var mode: SerialParser.Mode
        var fd: Int32
        var source: DispatchSourceRead
        var lineBuffer: Data = Data()
        var firmataBuffer: [UInt8] = []
    }

    private struct State {
        var sessions: [String: PortSession] = [:]
        var values: [String: Double] = [:]
        var recentChannels: [String] = []
        var lastError: String?
    }

    private let queue = DispatchQueue(label: "krama.serial.io")
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    deinit {
        disconnectAll()
    }

    public var connectedPorts: [String] { state.withLock { Array($0.sessions.keys).sorted() } }
    public var recentChannels: [String] { state.withLock { $0.recentChannels } }
    public var allValues: [String: Double] { state.withLock { $0.values } }
    public var lastError: String? { state.withLock { $0.lastError } }

    public func value(_ busAddress: String) -> Double? {
        state.withLock { $0.values[busAddress] }
    }

    /// Ingests text or Firmata frames directly (used both by live readers and deterministic unit tests).
    public func ingestTextLine(_ line: String, portSlug: String, mode: SerialParser.Mode = .auto) {
        let pairs = SerialParser.parseTextLine(line, mode: mode)
        record(pairs: pairs, portSlug: portSlug)
    }

    public func ingestFirmata(_ bytes: [UInt8], portSlug: String) {
        var copy = bytes
        let pairs = SerialParser.parseFirmataBytes(&copy)
        record(pairs: pairs, portSlug: portSlug)
    }

    private func record(pairs: [(channel: String, value: Double)], portSlug: String) {
        guard !pairs.isEmpty else { return }
        state.withLock { s in
            for (ch, val) in pairs {
                let addr = "/serial/\(portSlug)/\(ch)"
                s.values[addr] = val
                if !s.recentChannels.contains(addr) {
                    s.recentChannels.insert(addr, at: 0)
                    if s.recentChannels.count > 16 { s.recentChannels.removeLast() }
                }
            }
        }
    }

    public func connect(portPath: String, baud: Int = 57600, mode: SerialParser.Mode = .auto) throws {
        let resolved = URL(fileURLWithPath: portPath).standardizedFileURL.path
        guard resolved.hasPrefix("/dev/cu.") || resolved.hasPrefix("/dev/tty.") else {
            throw ConfigError(line: 0, message: "serial port must be a /dev/cu.* or /dev/tty.* device, got '\(portPath)'")
        }
        guard FileManager.default.fileExists(atPath: resolved) else {
            throw ConfigError(line: 0, message: "serial port '\(portPath)' not found")
        }
        disconnect(portPath: resolved)

        let fd = Darwin.open(resolved, O_RDWR | O_NOCTTY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            state.withLock { $0.lastError = "open '\(resolved)' failed: \(reason)" }
            throw ConfigError(line: 0, message: "cannot open serial port '\(resolved)': \(reason)")
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFCHR else {
            Darwin.close(fd)
            state.withLock { $0.lastError = "refused '\(portPath)': not a character device" }
            throw ConfigError(line: 0, message: "serial port '\(portPath)' is not a character device")
        }

        let safeBaud = min(max(baud, 50), 4_000_000)
        var tty = termios()
        if tcgetattr(fd, &tty) == 0 {
            cfmakeraw(&tty)
            cfsetspeed(&tty, speed_t(safeBaud))
            tty.c_cflag |= tcflag_t(CLOCAL | CREAD)
            _ = tcsetattr(fd, TCSANOW, &tty)
        }

        let slug = SerialParser.portSlug(for: resolved)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let session = PortSession(path: resolved, slug: slug, baud: safeBaud, mode: mode, fd: fd, source: src)
        state.withLock { s in
            s.sessions[resolved] = session
            s.lastError = nil
        }

        src.setEventHandler { [weak self] in self?.readPort(path: resolved) }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
    }

    public func disconnect(portPath: String) {
        let resolved = URL(fileURLWithPath: portPath).standardizedFileURL.path
        let session = state.withLock { $0.sessions.removeValue(forKey: resolved) ?? $0.sessions.removeValue(forKey: portPath) }
        session?.source.cancel()
    }

    public func disconnectAll() {
        let all = state.withLock { s -> [PortSession] in
            let list = Array(s.sessions.values)
            s.sessions.removeAll()
            return list
        }
        for s in all { s.source.cancel() }
    }

    /// Writes a text command or raw bytes to an open serial port; requires explicit `confirm == true` (safety gate §8.3 / §9.6).
    public func send(data: Data, toPort portPath: String, confirm: Bool) throws -> Int {
        guard confirm else {
            throw ConfigError(line: 0, message: "serial write blocked: explicit --confirm is required before sending to hardware")
        }
        let resolved = URL(fileURLWithPath: portPath).standardizedFileURL.path
        guard resolved.hasPrefix("/dev/cu.") || resolved.hasPrefix("/dev/tty.") else {
            throw ConfigError(line: 0, message: "serial write only allowed on /dev/cu.* or /dev/tty.* device nodes")
        }
        let fd = state.withLock { $0.sessions[resolved]?.fd }
        guard let fd else {
            throw ConfigError(line: 0, message: "serial port '\(portPath)' is not connected")
        }
        let written = data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.write(fd, base, data.count)
        }
        guard written >= 0 else {
            throw ConfigError(line: 0, message: "serial write failed: \(String(cString: strerror(errno)))")
        }
        return written
    }

    private func readPort(path: String) {
        guard let (fd, slug, mode) = state.withLock({ s -> (Int32, String, SerialParser.Mode)? in
            guard let sess = s.sessions[path] else { return nil }
            return (sess.fd, sess.slug, sess.mode)
        }) else { return }

        var buf = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return }
        let chunk = Array(buf[0..<n])

        if mode == .firmata {
            let pairs = state.withLock { s -> [(String, Double)] in
                guard var sess = s.sessions[path] else { return [] }
                sess.firmataBuffer.append(contentsOf: chunk)
                let parsed = SerialParser.parseFirmataBytes(&sess.firmataBuffer)
                s.sessions[path] = sess
                return parsed
            }
            record(pairs: pairs, portSlug: slug)
            return
        }

        // Line-based JSON / CSV (or auto-detect Firmata if high-bit command bytes appear)
        if mode == .auto, chunk.contains(where: { $0 >= 0x80 }) {
            let pairs = state.withLock { s -> [(String, Double)] in
                guard var sess = s.sessions[path] else { return [] }
                sess.firmataBuffer.append(contentsOf: chunk)
                let parsed = SerialParser.parseFirmataBytes(&sess.firmataBuffer)
                s.sessions[path] = sess
                return parsed
            }
            if !pairs.isEmpty {
                record(pairs: pairs, portSlug: slug)
                return
            }
        }

        let lines = state.withLock { s -> [String] in
            guard var sess = s.sessions[path] else { return [] }
            sess.lineBuffer.append(contentsOf: chunk)
            var out: [String] = []
            while let nl = sess.lineBuffer.firstIndex(of: 0x0A) {
                let lineData = sess.lineBuffer[sess.lineBuffer.startIndex..<nl]
                sess.lineBuffer.removeSubrange(sess.lineBuffer.startIndex...nl)
                out.append(String(decoding: lineData, as: UTF8.self))
            }
            if sess.lineBuffer.count > 16384 { sess.lineBuffer.removeAll() }
            s.sessions[path] = sess
            return out
        }
        for line in lines {
            ingestTextLine(line, portSlug: slug, mode: mode)
        }
    }
}
