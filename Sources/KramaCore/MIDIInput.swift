import CoreMIDI
import Foundation
import os

/// Every MIDI source on the Mac, listened to through CoreMIDI. Each control's last value is
/// kept at `/midi/<device>/ch<n>/<control>` (KRAMA_SPEC.md section 6.5). MIDI arrives on
/// CoreMIDI's thread; the values sit behind a lock, read from the main thread each frame.
public final class MIDIInput: @unchecked Sendable {
    private struct State {
        var values: [String: Double] = [:]
        /// When each control last moved, for listing the ones in use.
        var moved: [String: Date] = [:]
        /// Connected sources by the number passed with their messages.
        var names: [Int: String] = [:]
        var connected: Set<MIDIEndpointRef> = []
        /// Reassembly buffer for multi-packet MIDI 1.0 SysEx7 messages (e.g. MTC Full-Frame).
        var sysexBuffers: [Int: [UInt8]] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()

    /// Optional lock-free-safe callbacks for MIDI System Real-Time/Common (`0xF8`/`0xFA`/`0xFB`/`0xFC`/`0xF1`/`0xF2`)
    /// and SysEx messages (e.g. MTC Full-Frame), invoked on CoreMIDI's receive thread.
    public var onSystemMessage: (@Sendable (UInt8, UInt8, UInt8, Double) -> Void)?
    public var onSysEx: (@Sendable ([UInt8], Double) -> Void)?

    public init() throws {
        var status = MIDIClientCreateWithBlock("krama" as CFString, &client) { [weak self] notification in
            if notification.pointee.messageID == .msgSetupChanged { self?.connectAll() }  // a device came or went
        }
        guard status == noErr else { throw ConfigError(line: 0, message: "MIDI is not available (\(status))") }
        status = MIDIInputPortCreateWithProtocol(client, "krama in" as CFString, ._1_0, &port) { [weak self] list, source in
            self?.receive(list, from: Int(bitPattern: source))
        }
        guard status == noErr else { throw ConfigError(line: 0, message: "MIDI input could not open (\(status))") }
        connectAll()
    }

    deinit {
        MIDIPortDispose(port)
        MIDIClientDispose(client)
    }

    /// Connect to every source not yet connected. Runs on start and whenever devices change.
    public func connectAll() {
        let present = Set((0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) })
        state.withLock { $0.connected.formIntersection(present) }  // unplugged: connect again when it returns
        for index in 0..<MIDIGetNumberOfSources() {
            let source = MIDIGetSource(index)
            guard source != 0, !state.withLock({ $0.connected.contains(source) }) else { continue }
            var name: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name)
            let device = Signals.midiName(name?.takeRetainedValue() as String? ?? "midi")
            let tag = Int(source)  // passed back with every message from this source
            state.withLock { $0.names[tag] = device; $0.connected.insert(source) }
            MIDIPortConnectSource(port, source, UnsafeMutableRawPointer(bitPattern: tag))
        }
    }

    private func receive(_ list: UnsafePointer<MIDIEventList>, from tag: Int) {
        guard let device = state.withLock({ $0.names[tag] }) else { return }
        let hostNow = ProcessInfo.processInfo.systemUptime
        var changes: [(String, Double)] = []
        for packet in list.unsafeSequence() {
            let count = Int(packet.pointee.wordCount)
            withUnsafeBytes(of: packet.pointee.words) { raw in
                let words = raw.bindMemory(to: UInt32.self).prefix(count)
                var i = 0
                while i < words.count {
                    let word = words[i]
                    let msgType = word >> 28
                    if msgType == 0x2 {  // MIDI 1.0 Channel Voice (32-bit)
                        let status = UInt8((word >> 16) & 0xFF), data1 = UInt8((word >> 8) & 0x7F), data2 = UInt8(word & 0x7F)
                        if let (control, value) = Signals.midi(status: status, data1, data2) {
                            changes.append(("/midi/\(device)/\(control)", value))
                        }
                        i += 1
                    } else if msgType == 0x1 {  // MIDI 1.0 System Common & System Real-Time (32-bit: Clock, MTC QF, SPP)
                        let status = UInt8((word >> 16) & 0xFF)
                        let data1 = UInt8((word >> 8) & 0x7F)
                        let data2 = UInt8(word & 0x7F)
                        onSystemMessage?(status, data1, data2, hostNow)
                        i += 1
                    } else if msgType == 0x3, i + 1 < words.count {  // 64-bit Data (SysEx7)
                        let w0 = word
                        let w1 = words[i + 1]
                        let status = UInt8((w0 >> 20) & 0x0F)  // 0=complete, 1=start, 2=continue, 3=end
                        let byteCount = Int((w0 >> 16) & 0x0F)
                        let payload: [UInt8] = [
                            UInt8((w0 >> 8) & 0xFF),
                            UInt8(w0 & 0xFF),
                            UInt8((w1 >> 24) & 0xFF),
                            UInt8((w1 >> 16) & 0xFF),
                            UInt8((w1 >> 8) & 0xFF),
                            UInt8(w1 & 0xFF),
                        ]
                        let chunk = Array(payload.prefix(min(byteCount, 6)))
                        let completed: [UInt8]? = state.withLock { s in
                            switch status {
                            case 0: // Complete in one packet
                                s.sysexBuffers[tag] = nil
                                return chunk
                            case 1: // Start
                                s.sysexBuffers[tag] = chunk
                                return nil
                            case 2: // Continue
                                s.sysexBuffers[tag, default: []].append(contentsOf: chunk)
                                return nil
                            case 3: // End
                                var full = s.sysexBuffers[tag] ?? []
                                full.append(contentsOf: chunk)
                                s.sysexBuffers[tag] = nil
                                return full
                            default:
                                return nil
                            }
                        }
                        if let completed, !completed.isEmpty {
                            onSysEx?(completed, hostNow)
                        }
                        i += 2
                    } else {
                        i += 1
                    }
                }
            }
        }
        guard !changes.isEmpty else { return }
        let now = Date(), received = changes
        state.withLock { s in
            for (address, value) in received {
                if s.values[address] != value { s.moved[address] = now }  // repeats of the same value are not moves
                s.values[address] = value
            }
        }
    }

    /// The last value at a `/midi/...` address, or nil if that control has not moved.
    public func value(_ address: String) -> Double? { state.withLock { $0.values[address] } }

    /// Names of the connected devices, as they appear in addresses.
    public var devices: [String] { state.withLock { Array(Set($0.names.values)).sorted() } }

    /// Every control that has moved, most recent first.
    public var moved: [String] { state.withLock { s in s.moved.sorted { $0.value > $1.value }.map(\.key) } }

    /// When each control last changed value, for Learn.
    public var changes: [String: Date] { state.withLock { $0.moved } }
}

/// CoreMIDI sender for Patchbay `midi-out` nodes. Exposes a virtual MIDI source (`"Krama Out"`)
/// so DAWs and other apps on the Mac can receive immediately, and also routes to any matching
/// hardware or IAC MIDI destination by display name (or `"All"`).
public final class MIDIOutput: @unchecked Sendable {
    private var client = MIDIClientRef()
    private var outPort = MIDIPortRef()
    private var virtualSource = MIDIEndpointRef()
    public let virtualSourceName: String
    private let lock = NSLock()

    public init(name: String = "Krama Out") throws {
        self.virtualSourceName = name
        var status = MIDIClientCreateWithBlock("krama-out" as CFString, &client) { _ in }
        guard status == noErr else { throw ConfigError(line: 0, message: "MIDI output client unavailable (\(status))") }
        status = MIDIOutputPortCreate(client, "krama out" as CFString, &outPort)
        guard status == noErr else {
            MIDIClientDispose(client)
            throw ConfigError(line: 0, message: "MIDI output port failed (\(status))")
        }
        _ = MIDISourceCreateWithProtocol(client, name as CFString, ._1_0, &virtualSource)
    }

    deinit {
        if virtualSource != 0 { MIDIEndpointDispose(virtualSource) }
        if outPort != 0 { MIDIPortDispose(outPort) }
        if client != 0 { MIDIClientDispose(client) }
    }

    public func availableDestinations() -> [String] {
        var names: [String] = [virtualSourceName]
        let count = MIDIGetNumberOfDestinations()
        for i in 0..<count {
            let dest = MIDIGetDestination(i)
            guard dest != 0 else { continue }
            var cf: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(dest, kMIDIPropertyDisplayName, &cf)
            if let s = cf?.takeRetainedValue() as String?, !s.isEmpty {
                names.append(s)
            }
        }
        return names
    }

    public func sendCC(channel: Int, cc: Int, value: UInt8, destination: String = "Krama Out") {
        let ch = UInt8(min(max(channel - 1, 0), 15))
        let num = UInt8(min(max(cc, 0), 127))
        let val = min(value, 127)
        sendMIDI1Word(status: 0xB0 | ch, data1: num, data2: val, destination: destination)
    }

    public func sendNoteOn(channel: Int, note: Int, velocity: UInt8, destination: String = "Krama Out") {
        let ch = UInt8(min(max(channel - 1, 0), 15))
        let n = UInt8(min(max(note, 0), 127))
        let v = min(velocity, 127)
        sendMIDI1Word(status: 0x90 | ch, data1: n, data2: v, destination: destination)
    }

    public func sendNoteOff(channel: Int, note: Int, velocity: UInt8 = 0, destination: String = "Krama Out") {
        let ch = UInt8(min(max(channel - 1, 0), 15))
        let n = UInt8(min(max(note, 0), 127))
        let v = min(velocity, 127)
        sendMIDI1Word(status: 0x80 | ch, data1: n, data2: v, destination: destination)
    }

    public func sendPitchBend(channel: Int, value14Bit: UInt16, destination: String = "Krama Out") {
        let ch = UInt8(min(max(channel - 1, 0), 15))
        let clamped = min(value14Bit, 16_383)
        let lsb = UInt8(clamped & 0x7F)
        let msb = UInt8((clamped >> 7) & 0x7F)
        sendMIDI1Word(status: 0xE0 | ch, data1: lsb, data2: msb, destination: destination)
    }

    public func sendProgramChange(channel: Int, program: UInt8, destination: String = "Krama Out") {
        let ch = UInt8(min(max(channel - 1, 0), 15))
        let p = min(program, 127)
        sendMIDI1Word(status: 0xC0 | ch, data1: p, data2: 0, destination: destination)
    }

    /// Sends a MIDI 1.0 System Real-Time message (`0xF8` Clock, `0xFA` Start, `0xFB` Continue, `0xFC` Stop).
    public func sendSystemRealtime(_ status: UInt8, destination: String = "Krama Out") {
        let word: UInt32 = 0x1000_0000 | (UInt32(status) << 16)
        sendUMPWord(word, destination: destination)
    }

    private func sendMIDI1Word(status: UInt8, data1: UInt8, data2: UInt8, destination: String) {
        let word: UInt32 = 0x2000_0000
            | (UInt32(status) << 16)
            | (UInt32(data1 & 0x7F) << 8)
            | UInt32(data2 & 0x7F)
        sendUMPWord(word, destination: destination)
    }

    private func sendUMPWord(_ rawWord: UInt32, destination: String) {
        lock.lock()
        defer { lock.unlock() }
        var list = MIDIEventList()
        let packet = MIDIEventListInit(&list, ._1_0)
        var word = rawWord
        _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, 1, &word)

        let query = destination.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sendAll = query == "all" || query == "*"
        let wantVirtual = query.isEmpty
            || sendAll
            || query == virtualSourceName.lowercased()
            || query == "virtual"
            || Signals.midiName(virtualSourceName) == Signals.midiName(query)

        if wantVirtual, virtualSource != 0 {
            _ = MIDIReceivedEventList(virtualSource, &list)
        }
        guard !query.isEmpty, (!wantVirtual || sendAll), outPort != 0 else { return }

        let count = MIDIGetNumberOfDestinations()
        for i in 0..<count {
            let dest = MIDIGetDestination(i)
            guard dest != 0 else { continue }
            if sendAll {
                _ = MIDISendEventList(outPort, dest, &list)
                continue
            }
            var cf: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(dest, kMIDIPropertyDisplayName, &cf)
            let name = (cf?.takeRetainedValue() as String? ?? "").lowercased()
            if name.contains(query) || Signals.midiName(name).contains(Signals.midiName(query)) {
                _ = MIDISendEventList(outPort, dest, &list)
            }
        }
    }
}
