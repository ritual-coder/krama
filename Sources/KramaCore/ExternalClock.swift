import Foundation
import os

/// Synchronization source for Krama's Master Clock and Timeline (`KRAMA_SPEC.md` Phase 11.2).
public enum ClockSource: String, CaseIterable, Sendable, Codable, Equatable {
    case `internal` = "internal"
    case midiClock = "midi"
    case mtc = "mtc"
    case ltc = "ltc"
    case abletonLink = "link"

    public var shortLabel: String {
        switch self {
        case .internal: "INT"
        case .midiClock: "MIDI"
        case .mtc: "MTC"
        case .ltc: "LTC"
        case .abletonLink: "LINK"
        }
    }

    public var label: String {
        switch self {
        case .internal: "Internal"
        case .midiClock: "MIDI Clock"
        case .mtc: "MIDI Timecode (MTC)"
        case .ltc: "Linear Timecode (LTC)"
        case .abletonLink: "Ableton Link"
        }
    }

    public var isTimecode: Bool {
        self == .mtc || self == .ltc
    }

    public static func from(name: String) -> ClockSource? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "internal", "int", "local", "free": return .internal
        case "midi", "midiclock", "midi-clock", "midi_clock": return .midiClock
        case "mtc", "miditimecode", "midi-timecode": return .mtc
        case "ltc", "smpte", "audio-ltc": return .ltc
        case "link", "ableton", "abletonlink", "ableton-link": return .abletonLink
        default: return nil
        }
    }
}

/// SMPTE frame rate used by MTC and LTC timecodes.
public enum TimecodeRate: Int, CaseIterable, Sendable, Codable, Equatable {
    case fps24 = 0
    case fps25 = 1
    case fps2997Drop = 2
    case fps30 = 3

    public var framesPerSecond: Double {
        switch self {
        case .fps24: 24.0
        case .fps25: 25.0
        case .fps2997Drop: 30000.0 / 1001.0
        case .fps30: 30.0
        }
    }

    public var nominalFPS: Int {
        switch self {
        case .fps24: 24
        case .fps25: 25
        case .fps2997Drop: 30
        case .fps30: 30
        }
    }

    public var isDropFrame: Bool { self == .fps2997Drop }

    public var label: String {
        switch self {
        case .fps24: "24 fps"
        case .fps25: "25 fps"
        case .fps2997Drop: "29.97 DF"
        case .fps30: "30 fps"
        }
    }
}

/// SMPTE 12M timecode (`HH:MM:SS:FF` or `HH:MM:SS;FF` for drop-frame).
public struct SMPTETimecode: Sendable, Codable, Equatable {
    public var hours: Int
    public var minutes: Int
    public var seconds: Int
    public var frames: Int
    public var rate: TimecodeRate

    public init(hours: Int = 0, minutes: Int = 0, seconds: Int = 0, frames: Int = 0, rate: TimecodeRate = .fps30) {
        self.rate = rate
        self.hours = min(max(hours, 0), 23)
        self.minutes = min(max(minutes, 0), 59)
        self.seconds = min(max(seconds, 0), 59)
        self.frames = min(max(frames, 0), max(0, rate.nominalFPS - 1))
    }

    /// Converts SMPTE timecode to elapsed seconds (accounting for 29.97 drop-frame numbering).
    public var totalSeconds: Double {
        let totalMinutes = hours * 60 + minutes
        if rate.isDropFrame {
            let dropped = 2 * (totalMinutes - (totalMinutes / 10))
            let totalFrames = (hours * 3600 + minutes * 60 + seconds) * 30 + frames - dropped
            return max(0, Double(totalFrames) / rate.framesPerSecond)
        }
        let totalFrames = (hours * 3600 + minutes * 60 + seconds) * rate.nominalFPS + frames
        return max(0, Double(totalFrames) / rate.framesPerSecond)
    }

    public static func from(seconds rawSeconds: Double, rate: TimecodeRate = .fps30) -> SMPTETimecode {
        let clamped = max(0, rawSeconds.isFinite ? rawSeconds : 0)
        var totalFrames = Int((clamped * rate.framesPerSecond).rounded(.down))
        if rate.isDropFrame {
            // Exact SMPTE 29.97 drop-frame frame-number expansion
            let d = totalFrames / 17982
            let m = totalFrames % 17982
            totalFrames += 18 * d + (m > 1 ? 2 * ((m - 2) / 1798) : 0)
        }
        let fps = rate.nominalFPS
        let ff = totalFrames % fps
        let totalSecs = totalFrames / fps
        let ss = totalSecs % 60
        let totalMins = totalSecs / 60
        let mm = totalMins % 60
        let hh = (totalMins / 60) % 24
        return SMPTETimecode(hours: hh, minutes: mm, seconds: ss, frames: ff, rate: rate)
    }

    public var formatted: String {
        let sep = rate.isDropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, sep, frames)
    }
}

// MARK: - MIDI Clock (24 PPQN) Receiver

/// Tracks MIDI 1.0 Timing Clock (`0xF8`), Start (`0xFA`), Continue (`0xFB`), Stop (`0xFC`),
/// and Song Position Pointer (`0xF2`).
public struct MIDIClockReceiver: Sendable, Equatable {
    public private(set) var bpm: Double = 120.0
    public private(set) var tickCount: Int64 = 0
    public private(set) var isPlaying: Bool = false
    public private(set) var lastTickHostTime: Double?

    private var recentDeltas: [Double] = []
    private let maxWindow = 24  // 1 quarter-note smoothing window

    public init() {}

    public var beats: Double { Double(tickCount) / 24.0 }

    public func isLocked(at now: Double) -> Bool {
        guard let last = lastTickHostTime else { return false }
        return (now - last) < 0.6
    }

    public mutating func handleMessage(status: UInt8, data1: UInt8 = 0, data2: UInt8 = 0, hostTime: Double) {
        switch status {
        case 0xF8: // Timing Clock (24 PPQN)
            if let last = lastTickHostTime {
                let dt = hostTime - last
                if dt > 0.005 && dt < 0.25 {
                    recentDeltas.append(dt)
                    if recentDeltas.count > maxWindow { recentDeltas.removeFirst(recentDeltas.count - maxWindow) }
                    let avg = recentDeltas.reduce(0, +) / Double(recentDeltas.count)
                    if avg > 1e-6 {
                        let rawBPM = 60.0 / (avg * 24.0)
                        bpm = min(max(rawBPM, 20.0), 300.0)
                    }
                } else if dt >= 0.25 {
                    recentDeltas.removeAll(keepingCapacity: true)
                }
            }
            lastTickHostTime = hostTime
            if isPlaying {
                tickCount += 1
            }
        case 0xFA: // Start
            tickCount = 0
            isPlaying = true
            lastTickHostTime = hostTime
        case 0xFB: // Continue
            isPlaying = true
            lastTickHostTime = hostTime
        case 0xFC: // Stop
            isPlaying = false
        case 0xF2: // Song Position Pointer (14-bit MIDI beats = 1/16th notes = 6 clocks)
            let spp = Int64(data1 & 0x7F) | (Int64(data2 & 0x7F) << 7)
            tickCount = spp * 6
        default:
            break
        }
    }
}

// MARK: - MIDI Timecode (MTC) Receiver

/// Decodes MTC Quarter-Frame messages (`0xF1`) and MTC Full-Frame SysEx (`F0 7F <dev> 01 01 hr mn sc fr F7`).
public struct MTCReceiver: Sendable, Equatable {
    public private(set) var timecode = SMPTETimecode()
    public private(set) var lastUpdateHostTime: Double?
    public private(set) var isRunning: Bool = false

    private var nibbles = [UInt8](repeating: 0, count: 8)
    private var receivedMask: UInt8 = 0
    private var lastPiece: Int?

    public init() {}

    public func isLocked(at now: Double) -> Bool {
        guard let last = lastUpdateHostTime else { return false }
        return (now - last) < 0.5
    }

    /// Interpolated current seconds (freewheels smoothly across the ~8ms between quarter-frames).
    public func currentSeconds(at now: Double) -> Double {
        let base = timecode.totalSeconds
        guard isRunning, let last = lastUpdateHostTime else { return base }
        let dt = now - last
        if dt > 0 && dt < 0.25 {
            return base + dt
        }
        return base
    }

    public mutating func handleQuarterFrame(_ data1: UInt8, hostTime: Double) {
        let piece = Int((data1 >> 4) & 0x07)
        let value = data1 & 0x0F
        nibbles[piece] = value
        receivedMask |= (1 << piece)
        lastUpdateHostTime = hostTime
        isRunning = true

        // Complete 8-piece cycle (forward ends on piece 7, reverse ends on piece 0)
        if receivedMask == 0xFF && ((piece == 7 && lastPiece == 6) || (piece == 0 && lastPiece == 1)) {
            let ff = Int(nibbles[0] | ((nibbles[1] & 0x01) << 4))
            let ss = Int(nibbles[2] | ((nibbles[3] & 0x03) << 4))
            let mm = Int(nibbles[4] | ((nibbles[5] & 0x03) << 4))
            let hh = Int(nibbles[6] | ((nibbles[7] & 0x01) << 4))
            let rateCode = Int((nibbles[7] >> 1) & 0x03)
            let rate = TimecodeRate(rawValue: rateCode) ?? .fps30

            // Per MTC spec, 8 quarter-frames span 2 frames; add 2 frames when running forward so timecode is current.
            let forward = (piece == 7)
            let decoded = SMPTETimecode(hours: hh, minutes: mm, seconds: ss, frames: ff, rate: rate)
            if forward {
                timecode = SMPTETimecode.from(seconds: decoded.totalSeconds + (2.0 / rate.framesPerSecond), rate: rate)
            } else {
                timecode = decoded
            }
        }
        lastPiece = piece
    }

    /// Parses an MTC Full-Frame SysEx message: `F0 7F <device> 01 01 <hr|rate> <mn> <sc> <fr> F7`.
    @discardableResult
    public mutating func handleSysEx(_ bytes: [UInt8], hostTime: Double) -> Bool {
        // Accept with or without leading 0xF0 / trailing 0xF7
        var body = bytes
        if body.first == 0xF0 { body.removeFirst() }
        if body.last == 0xF7 { body.removeLast() }
        guard body.count >= 8,
              body[0] == 0x7F, // Universal Real Time SysEx
              body[2] == 0x01, // MIDI Time Code
              body[3] == 0x01  // Full Message
        else { return false }

        let hrByte = body[4]
        let rateCode = Int((hrByte >> 5) & 0x03)
        let rate = TimecodeRate(rawValue: rateCode) ?? .fps30
        let hh = Int(hrByte & 0x1F)
        let mm = Int(body[5] & 0x3F)
        let ss = Int(body[6] & 0x3F)
        let ff = Int(body[7] & 0x1F)
        timecode = SMPTETimecode(hours: hh, minutes: mm, seconds: ss, frames: ff, rate: rate)
        lastUpdateHostTime = hostTime
        isRunning = false
        receivedMask = 0
        lastPiece = nil
        return true
    }

    /// Generates the 8 MTC Quarter-Frame data bytes for a given timecode (useful for testing & sync output).
    public static func quarterFrames(for tc: SMPTETimecode) -> [UInt8] {
        let f = UInt8(tc.frames & 0x1F)
        let s = UInt8(tc.seconds & 0x3F)
        let m = UInt8(tc.minutes & 0x3F)
        let h = UInt8(tc.hours & 0x1F)
        let r = UInt8(tc.rate.rawValue & 0x03)
        return [
            (0 << 4) | (f & 0x0F),
            (1 << 4) | ((f >> 4) & 0x01),
            (2 << 4) | (s & 0x0F),
            (3 << 4) | ((s >> 4) & 0x03),
            (4 << 4) | (m & 0x0F),
            (5 << 4) | ((m >> 4) & 0x03),
            (6 << 4) | (h & 0x0F),
            (7 << 4) | ((h >> 4) & 0x01) | (r << 1),
        ]
    }
}

// MARK: - SMPTE 12M Linear Timecode (LTC) Audio Decoder & Encoder

/// Pure-Swift SMPTE 12M 80-bit biphase-mark (Manchester) Linear Timecode decoder for live audio feeds.
public struct LTCDecoder: Sendable, Equatable {
    /// Forward 16-bit SMPTE LTC sync word (bits 64..79 transmitted LSB-first: `0011 1111 1111 1101`).
    public static let forwardSyncWord: UInt16 = 0xBFFC

    public private(set) var timecode = SMPTETimecode()
    public private(set) var lastFrameHostTime: Double?
    public private(set) var decodedFrameCount: Int = 0
    public private(set) var detectedRate: TimecodeRate = .fps30

    private var lastSign: Bool = false
    private var samplesSinceEdge: Double = 0
    private var estimatedBitPeriod: Double = 48000.0 / 2400.0  // default 30fps @ 48kHz
    private var pendingHalfBit: Bool = false
    private var bitShiftLo: UInt64 = 0  // bits 0..63
    private var bitShiftHi: UInt16 = 0  // bits 64..79 (sync word)
    private var sampleRate: Double = 48000.0
    private var lastFrameSamplePosition: Int64 = 0
    private var totalSamplesProcessed: Int64 = 0

    public init(sampleRate: Double = 48000.0) {
        self.sampleRate = max(8000.0, sampleRate)
        self.estimatedBitPeriod = self.sampleRate / 2400.0
    }

    public func isLocked(at now: Double) -> Bool {
        guard let last = lastFrameHostTime else { return false }
        return (now - last) < 0.5
    }

    public func currentSeconds(at now: Double) -> Double {
        let base = timecode.totalSeconds
        guard let last = lastFrameHostTime else { return base }
        let dt = now - last
        if dt > 0 && dt < 0.25 {
            return base + dt
        }
        return base
    }

    public mutating func reset(sampleRate: Double? = nil) {
        if let sr = sampleRate, sr >= 8000 {
            self.sampleRate = sr
            self.estimatedBitPeriod = sr / 2400.0
        }
        samplesSinceEdge = 0
        pendingHalfBit = false
        bitShiftLo = 0
        bitShiftHi = 0
    }

    /// Feeds mono PCM samples into the SMPTE biphase-mark decoder.
    /// Returns the newly decoded timecode whenever a complete 80-bit LTC frame finishes.
    @discardableResult
    public mutating func process(samples: UnsafeBufferPointer<Float>, sampleRate sr: Double, hostTime: Double) -> SMPTETimecode? {
        guard !samples.isEmpty else { return nil }
        if sr >= 8000 && abs(sr - sampleRate) > 1.0 {
            sampleRate = sr
            estimatedBitPeriod = sr / 2400.0
        }
        var latestDecoded: SMPTETimecode?
        let minPeriod = sampleRate / 6000.0  // reject high-frequency noise glitches
        let maxPeriod = sampleRate / 900.0   // reject silence / DC drift

        for i in 0..<samples.count {
            totalSamplesProcessed += 1
            let s = samples[i]
            samplesSinceEdge += 1.0

            // Schmitt-trigger hysteresis around 0 to reject noise floor jitter
            let threshold: Float = 0.008
            let nextSign: Bool
            if s > threshold { nextSign = true }
            else if s < -threshold { nextSign = false }
            else { continue }

            guard nextSign != lastSign else { continue }
            lastSign = nextSign

            let interval = samplesSinceEdge
            samplesSinceEdge = 0

            guard interval >= minPeriod && interval <= maxPeriod else {
                pendingHalfBit = false
                continue
            }

            // Classify transition interval as half-bit ('1' bit = two half-bit transitions) or full-bit ('0' bit)
            let halfThreshold = estimatedBitPeriod * 0.72
            if interval < halfThreshold {
                // Half-bit transition
                if pendingHalfBit {
                    // Second half of a '1' bit
                    pendingHalfBit = false
                    estimatedBitPeriod = estimatedBitPeriod * 0.90 + (interval * 2.0) * 0.10
                    if let tc = pushBit(1, hostTime: hostTime) {
                        latestDecoded = tc
                    }
                } else {
                    pendingHalfBit = true
                }
            } else {
                // Full-bit transition ('0' bit)
                pendingHalfBit = false
                estimatedBitPeriod = estimatedBitPeriod * 0.90 + interval * 0.10
                if let tc = pushBit(0, hostTime: hostTime) {
                    latestDecoded = tc
                }
            }
        }
        return latestDecoded
    }

    public mutating func process(samples: [Float], sampleRate: Double, hostTime: Double) -> SMPTETimecode? {
        samples.withUnsafeBufferPointer { buf in
            process(samples: buf, sampleRate: sampleRate, hostTime: hostTime)
        }
    }

    private mutating func pushBit(_ bit: UInt8, hostTime: Double) -> SMPTETimecode? {
        // Shift 80-bit register right by 1, inserting the newest bit at bit 79 (MSB of bitShiftHi)
        let carryFromHi = UInt64(bitShiftHi & 1) << 63
        bitShiftLo = (bitShiftLo >> 1) | carryFromHi
        bitShiftHi = (bitShiftHi >> 1) | (UInt16(bit & 1) << 15)

        guard bitShiftHi == Self.forwardSyncWord else { return nil }

        // Decode BCD fields from bits 0..63 per SMPTE 12M
        let frameUnits = Int(bitShiftLo & 0x0F)
        let frameTens  = Int((bitShiftLo >> 8) & 0x03)
        let dropFrame  = ((bitShiftLo >> 10) & 0x01) != 0
        let secUnits   = Int((bitShiftLo >> 16) & 0x0F)
        let secTens    = Int((bitShiftLo >> 24) & 0x07)
        let minUnits   = Int((bitShiftLo >> 32) & 0x0F)
        let minTens    = Int((bitShiftLo >> 40) & 0x07)
        let hourUnits  = Int((bitShiftLo >> 48) & 0x0F)
        let hourTens   = Int((bitShiftLo >> 56) & 0x03)

        let ff = frameTens * 10 + frameUnits
        let ss = secTens * 10 + secUnits
        let mm = minTens * 10 + minUnits
        let hh = hourTens * 10 + hourUnits
        guard hh < 24, mm < 60, ss < 60, ff < 30 else { return nil }

        // Estimate frame rate from measured frame length or bit period
        let frameSamples = totalSamplesProcessed - lastFrameSamplePosition
        lastFrameSamplePosition = totalSamplesProcessed
        let approxFPS: Double
        if frameSamples > 0 && Double(frameSamples) < sampleRate * 0.1 {
            approxFPS = sampleRate / Double(frameSamples)
        } else {
            approxFPS = sampleRate / (estimatedBitPeriod * 80.0)
        }
        let rate: TimecodeRate
        if dropFrame {
            rate = .fps2997Drop
        } else if approxFPS < 24.5 {
            rate = .fps24
        } else if approxFPS < 27.5 {
            rate = .fps25
        } else {
            rate = .fps30
        }

        detectedRate = rate
        timecode = SMPTETimecode(hours: hh, minutes: mm, seconds: ss, frames: ff, rate: rate)
        lastFrameHostTime = hostTime
        decodedFrameCount += 1
        return timecode
    }
}

/// SMPTE 12M LTC audio encoder for self-testing and LTC timecode generation.
public enum LTCEncoder {
    /// Packs an `SMPTETimecode` into its 80-bit SMPTE 12M frame (`(lo64, syncWord16)`).
    public static func packFrame(_ tc: SMPTETimecode) -> (UInt64, UInt16) {
        var lo: UInt64 = 0
        lo |= UInt64(tc.frames % 10) & 0x0F
        lo |= (UInt64(tc.frames / 10) & 0x03) << 8
        if tc.rate.isDropFrame { lo |= (1 << 10) }
        lo |= (UInt64(tc.seconds % 10) & 0x0F) << 16
        lo |= (UInt64(tc.seconds / 10) & 0x07) << 24
        lo |= (UInt64(tc.minutes % 10) & 0x0F) << 32
        lo |= (UInt64(tc.minutes / 10) & 0x07) << 40
        lo |= (UInt64(tc.hours % 10) & 0x0F) << 48
        lo |= (UInt64(tc.hours / 10) & 0x03) << 56
        // Set biphase mark polarity correction bit (bit 27 for 24/30fps, bit 59 for 25fps) for even zeros
        let onesInFrame = lo.nonzeroBitCount + LTCDecoder.forwardSyncWord.nonzeroBitCount
        if onesInFrame % 2 != 0 {
            let polarityBit: UInt64 = (tc.rate == .fps25) ? 59 : 27
            lo |= (1 << polarityBit)
        }
        return (lo, LTCDecoder.forwardSyncWord)
    }

    /// Synthesizes biphase-mark PCM audio samples for a sequence of consecutive LTC frames.
    public static func encodeFrames(
        startingAt startTC: SMPTETimecode,
        count: Int,
        sampleRate: Double = 48000.0,
        amplitude: Float = 0.6
    ) -> [Float] {
        guard count > 0 else { return [] }
        let samplesPerBit = sampleRate / (startTC.rate.framesPerSecond * 80.0)
        var out: [Float] = []
        out.reserveCapacity(Int(Double(count * 80) * samplesPerBit) + 16)
        var level: Float = amplitude
        var phaseCursor: Double = 0.0
        var totalGenerated = 0

        for f in 0..<count {
            let tc = SMPTETimecode.from(
                seconds: startTC.totalSeconds + Double(f) / startTC.rate.framesPerSecond + 1e-6,
                rate: startTC.rate
            )
            let (lo, hi) = packFrame(tc)
            for bitIndex in 0..<80 {
                let bit: Bool = bitIndex < 64
                    ? ((lo >> bitIndex) & 1) != 0
                    : ((hi >> (bitIndex - 64)) & 1) != 0

                // Always transition at start of every bit cell
                level = -level
                let midTarget = phaseCursor + samplesPerBit * 0.5
                let endTarget = phaseCursor + samplesPerBit

                while Double(totalGenerated) < midTarget {
                    out.append(level)
                    totalGenerated += 1
                }
                if bit {
                    // '1' bit transitions again at the midpoint of the bit cell
                    level = -level
                }
                while Double(totalGenerated) < endTarget {
                    out.append(level)
                    totalGenerated += 1
                }
                phaseCursor = endTarget
            }
        }
        return out
    }
}

// MARK: - Ableton Link Helper-Process Client (KRAMA_SPEC.md §15)

/// Isolated IPC client for the external GPL `krama-link` helper process (`KRAMA_SPEC.md` §15),
/// keeping Ableton Link's GPL code strictly outside the MIT Krama binary.
///
/// NDJSON protocol over stdin/stdout:
/// - Helper -> Krama: `{"bpm":124.0,"beat":16.25,"phase":0.25,"quantum":4.0,"peers":2,"playing":true}`
/// - Krama -> Helper: `{"cmd":"set_tempo","bpm":128.0}` / `{"cmd":"set_playing","playing":true}` / `{"cmd":"set_quantum","quantum":4.0}`
public final class AbletonLinkBridge: @unchecked Sendable {
    public struct State: Sendable, Equatable {
        public var enabled: Bool = false
        public var helperRunning: Bool = false
        public var helperPath: String? = nil
        public var bpm: Double = 120.0
        public var beat: Double = 0.0
        public var phase: Double = 0.0
        public var quantum: Double = 4.0
        public var peers: Int = 0
        public var isPlaying: Bool = true
        public var lastUpdateHostTime: Double? = nil
        public var statusMessage: String = "Disabled"
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let procLock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var readBuffer = Data()

    public init() {}

    deinit {
        stop()
    }

    public var snapshot: State { lock.withLock { $0 } }

    public func isLocked(at now: Double) -> Bool {
        lock.withLock { s in
            guard s.enabled, let last = s.lastUpdateHostTime else { return false }
            return (now - last) < 1.5
        }
    }

    /// Searches standard installation locations for the separate `krama-link` GPL helper binary.
    public static func locateHelper(customPath: String? = nil) -> String? {
        var candidates: [String] = []
        if let customPath, !customPath.isEmpty {
            candidates.append((customPath as NSString).expandingTildeInPath)
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().path {
            candidates.append((exeDir as NSString).appendingPathComponent("krama-link"))
        }
        let home = NSHomeDirectory()
        candidates.append((home as NSString).appendingPathComponent(".krama/bin/krama-link"))
        candidates.append("/opt/homebrew/bin/krama-link")
        candidates.append("/usr/local/bin/krama-link")

        let fm = FileManager.default
        for path in candidates {
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    public func start(customHelperPath: String? = nil) {
        stop()
        guard let path = Self.locateHelper(customPath: customHelperPath) else {
            lock.withLock { s in
                s.enabled = true
                s.helperRunning = false
                s.helperPath = nil
                s.statusMessage = "krama-link helper not installed (place binary in ~/.krama/bin/krama-link)"
            }
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            self?.consumeStdout(chunk)
        }
        proc.terminationHandler = { [weak self] _ in
            self?.lock.withLock { s in
                s.helperRunning = false
                if s.enabled { s.statusMessage = "krama-link helper exited" }
            }
        }

        do {
            try proc.run()
            procLock.lock()
            process = proc
            stdinPipe = inPipe
            stdoutPipe = outPipe
            procLock.unlock()
            lock.withLock { s in
                s.enabled = true
                s.helperRunning = true
                s.helperPath = path
                s.statusMessage = "Connected to krama-link"
            }
        } catch {
            lock.withLock { s in
                s.enabled = true
                s.helperRunning = false
                s.helperPath = path
                s.statusMessage = "Failed to launch krama-link: \(error.localizedDescription)"
            }
        }
    }

    public func stop() {
        procLock.lock()
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        readBuffer.removeAll(keepingCapacity: false)
        procLock.unlock()
        lock.withLock { s in
            s.enabled = false
            s.helperRunning = false
            s.peers = 0
            s.statusMessage = "Disabled"
        }
    }

    public func sendTempo(_ bpm: Double) {
        let clamped = min(max(bpm.isFinite ? bpm : 120.0, 20.0), 300.0)
        sendCommand(["cmd": "set_tempo", "bpm": clamped])
    }

    public func sendPlaying(_ playing: Bool) {
        sendCommand(["cmd": "set_playing", "playing": playing])
    }

    public func sendQuantum(_ quantum: Double) {
        let q = min(max(quantum.isFinite ? quantum : 4.0, 1.0), 16.0)
        sendCommand(["cmd": "set_quantum", "quantum": q])
    }

    /// Directly injects a Link state update (used by NDJSON parser, CLI testing, and unit tests).
    public func injectState(
        bpm: Double,
        beat: Double,
        phase: Double? = nil,
        quantum: Double = 4.0,
        peers: Int = 1,
        playing: Bool = true,
        hostTime: Double
    ) {
        let q = max(1.0, quantum.isFinite ? quantum : 4.0)
        let b = max(0.0, beat.isFinite ? beat : 0.0)
        let ph = phase ?? b.truncatingRemainder(dividingBy: q)
        lock.withLock { s in
            s.enabled = true
            s.bpm = min(max(bpm.isFinite ? bpm : 120.0, 20.0), 300.0)
            s.beat = b
            s.phase = ph
            s.quantum = q
            s.peers = max(0, peers)
            s.isPlaying = playing
            s.lastUpdateHostTime = hostTime
            s.statusMessage = s.peers == 1 ? "Link · 1 peer" : "Link · \(s.peers) peers"
        }
    }

    /// Parses an NDJSON state line from `krama-link`.
    @discardableResult
    public func parseLine(_ line: String, hostTime: Double) -> Bool {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bpm = obj["bpm"] as? Double,
              let beat = obj["beat"] as? Double
        else { return false }
        let phase = obj["phase"] as? Double
        let quantum = obj["quantum"] as? Double ?? 4.0
        let peers = obj["peers"] as? Int ?? 0
        let playing = obj["playing"] as? Bool ?? true
        injectState(bpm: bpm, beat: beat, phase: phase, quantum: quantum, peers: peers, playing: playing, hostTime: hostTime)
        return true
    }

    private func consumeStdout(_ chunk: Data) {
        procLock.lock()
        readBuffer.append(chunk)
        var lines: [String] = []
        while let nl = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: readBuffer.startIndex..<nl)
            readBuffer.removeSubrange(readBuffer.startIndex...nl)
            if let s = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                lines.append(s)
            }
        }
        procLock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        for line in lines {
            _ = parseLine(line, hostTime: now)
        }
    }

    private func sendCommand(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        var packet = data
        packet.append(0x0A)
        procLock.lock()
        let handle = stdinPipe?.fileHandleForWriting
        procLock.unlock()
        try? handle?.write(contentsOf: packet)
    }
}

// MARK: - Unified ExternalClockEngine

/// Thread-safe external clock hub combining MIDI Clock, MTC, SMPTE LTC, and Ableton Link (`KRAMA_SPEC.md` Phase 11.2).
public final class ExternalClockEngine: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public var source: ClockSource
        public var locked: Bool
        public var isPlaying: Bool
        public var bpm: Double
        public var beats: Double
        public var beatPhase: Double
        public var barPhase: Double
        public var timecode: SMPTETimecode
        public var timecodeSeconds: Double
        public var timecodeOffset: Double
        public var lockTimeline: Bool
        public var midiClockOut: Bool
        public var ltcNodeName: String?
        public var linkPeers: Int
        public var linkHelperRunning: Bool
        public var statusText: String
    }

    private struct InternalState {
        var source: ClockSource = .internal
        var lockTimeline: Bool = true
        var midiClockOut: Bool = false
        var timecodeOffset: Double = 0.0
        var ltcNodeName: String? = nil
        var linkHelperCustomPath: String? = nil
        var midiClock = MIDIClockReceiver()
        var mtc = MTCReceiver()
        var ltc = LTCDecoder()
    }

    private let lock = OSAllocatedUnfairLock(initialState: InternalState())
    public let link = AbletonLinkBridge()

    public init() {}

    public var source: ClockSource {
        get { lock.withLock { $0.source } }
        set {
            let customPath: String? = lock.withLock { s in
                s.source = newValue
                return s.linkHelperCustomPath
            }
            if newValue == .abletonLink {
                link.start(customHelperPath: customPath)
            } else {
                link.stop()
            }
        }
    }

    public var lockTimeline: Bool {
        get { lock.withLock { $0.lockTimeline } }
        set { lock.withLock { $0.lockTimeline = newValue } }
    }

    public var midiClockOut: Bool {
        get { lock.withLock { $0.midiClockOut } }
        set { lock.withLock { $0.midiClockOut = newValue } }
    }

    public var timecodeOffset: Double {
        get { lock.withLock { $0.timecodeOffset } }
        set { lock.withLock { $0.timecodeOffset = newValue.isFinite ? newValue : 0.0 } }
    }

    public var ltcNodeName: String? {
        get { lock.withLock { $0.ltcNodeName } }
        set { lock.withLock { $0.ltcNodeName = newValue } }
    }

    public var linkHelperCustomPath: String? {
        get { lock.withLock { $0.linkHelperCustomPath } }
        set { lock.withLock { $0.linkHelperCustomPath = newValue } }
    }

    /// Feed a MIDI 1.0 System Real-Time / System Common message (safe from CoreMIDI thread).
    public func handleMIDISystem(status: UInt8, data1: UInt8, data2: UInt8, hostTime: Double) {
        lock.withLock { s in
            switch status {
            case 0xF8, 0xFA, 0xFB, 0xFC, 0xF2:
                s.midiClock.handleMessage(status: status, data1: data1, data2: data2, hostTime: hostTime)
            case 0xF1:
                s.mtc.handleQuarterFrame(data1, hostTime: hostTime)
            default:
                break
            }
        }
    }

    /// Feed a MIDI SysEx payload (safe from CoreMIDI thread; decodes MTC Full-Frame messages).
    public func handleMIDISysEx(_ bytes: [UInt8], hostTime: Double) {
        lock.withLock { s in
            _ = s.mtc.handleSysEx(bytes, hostTime: hostTime)
        }
    }

    /// Feed mono audio PCM samples for SMPTE LTC decoding (safe from audio tap thread).
    public func feedLTCSamples(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, hostTime: Double) {
        nonisolated(unsafe) let buf = samples
        lock.withLock { s in
            guard s.source == .ltc else { return }
            _ = s.ltc.process(samples: buf, sampleRate: sampleRate, hostTime: hostTime)
        }
    }

    public func feedLTCSamples(_ samples: [Float], sampleRate: Double, hostTime: Double) {
        samples.withUnsafeBufferPointer { buf in
            feedLTCSamples(buf, sampleRate: sampleRate, hostTime: hostTime)
        }
    }

    /// Returns a consistent snapshot of the active clock source at `hostTime` (`ProcessInfo.processInfo.systemUptime`).
    public func snapshot(at hostTime: Double, internalClock: MasterClock) -> Snapshot {
        let linkState = link.snapshot
        let linkLocked = link.isLocked(at: hostTime)
        return lock.withLock { s in
            switch s.source {
            case .internal:
                let tc = SMPTETimecode.from(seconds: max(0, internalClock.seconds + s.timecodeOffset), rate: .fps30)
                return Snapshot(
                    source: .internal,
                    locked: true,
                    isPlaying: internalClock.isPlaying,
                    bpm: internalClock.bpm,
                    beats: internalClock.beatsTotal,
                    beatPhase: internalClock.beatPhase,
                    barPhase: internalClock.barPhase,
                    timecode: tc,
                    timecodeSeconds: max(0, internalClock.seconds + s.timecodeOffset),
                    timecodeOffset: s.timecodeOffset,
                    lockTimeline: s.lockTimeline,
                    midiClockOut: s.midiClockOut,
                    ltcNodeName: s.ltcNodeName,
                    linkPeers: 0,
                    linkHelperRunning: false,
                    statusText: String(format: "Internal · %.1f BPM", internalClock.bpm)
                )
            case .midiClock:
                let locked = s.midiClock.isLocked(at: hostTime)
                let bpm = locked ? s.midiClock.bpm : internalClock.bpm
                let beats = locked ? s.midiClock.beats : internalClock.beatsTotal
                let beatPhase = beats - floor(beats)
                let bar = beats / 4.0
                let barPhase = bar - floor(bar)
                let secs = beats * 60.0 / max(20.0, bpm)
                let tc = SMPTETimecode.from(seconds: max(0, secs + s.timecodeOffset), rate: .fps30)
                return Snapshot(
                    source: .midiClock,
                    locked: locked,
                    isPlaying: locked ? s.midiClock.isPlaying : internalClock.isPlaying,
                    bpm: bpm,
                    beats: beats,
                    beatPhase: beatPhase,
                    barPhase: barPhase,
                    timecode: tc,
                    timecodeSeconds: max(0, secs + s.timecodeOffset),
                    timecodeOffset: s.timecodeOffset,
                    lockTimeline: s.lockTimeline,
                    midiClockOut: s.midiClockOut,
                    ltcNodeName: s.ltcNodeName,
                    linkPeers: 0,
                    linkHelperRunning: false,
                    statusText: locked
                        ? String(format: "MIDI Clock · %.1f BPM", bpm)
                        : "MIDI Clock · Waiting for 0xF8…"
                )
            case .mtc:
                let locked = s.mtc.isLocked(at: hostTime)
                let secs = max(0, s.mtc.currentSeconds(at: hostTime) + s.timecodeOffset)
                let tc = SMPTETimecode.from(seconds: secs, rate: s.mtc.timecode.rate)
                let beats = secs * internalClock.bpm / 60.0
                return Snapshot(
                    source: .mtc,
                    locked: locked,
                    isPlaying: locked && s.mtc.isRunning,
                    bpm: internalClock.bpm,
                    beats: beats,
                    beatPhase: beats - floor(beats),
                    barPhase: (beats / 4.0) - floor(beats / 4.0),
                    timecode: tc,
                    timecodeSeconds: secs,
                    timecodeOffset: s.timecodeOffset,
                    lockTimeline: s.lockTimeline,
                    midiClockOut: s.midiClockOut,
                    ltcNodeName: s.ltcNodeName,
                    linkPeers: 0,
                    linkHelperRunning: false,
                    statusText: locked ? "MTC · \(tc.formatted) (\(tc.rate.label))" : "MTC · Waiting for timecode…"
                )
            case .ltc:
                let locked = s.ltc.isLocked(at: hostTime)
                let secs = max(0, s.ltc.currentSeconds(at: hostTime) + s.timecodeOffset)
                let tc = SMPTETimecode.from(seconds: secs, rate: s.ltc.detectedRate)
                let beats = secs * internalClock.bpm / 60.0
                let nodeTag = s.ltcNodeName.map { " [\($0)]" } ?? ""
                return Snapshot(
                    source: .ltc,
                    locked: locked,
                    isPlaying: locked,
                    bpm: internalClock.bpm,
                    beats: beats,
                    beatPhase: beats - floor(beats),
                    barPhase: (beats / 4.0) - floor(beats / 4.0),
                    timecode: tc,
                    timecodeSeconds: secs,
                    timecodeOffset: s.timecodeOffset,
                    lockTimeline: s.lockTimeline,
                    midiClockOut: s.midiClockOut,
                    ltcNodeName: s.ltcNodeName,
                    linkPeers: 0,
                    linkHelperRunning: false,
                    statusText: locked
                        ? "LTC · \(tc.formatted) (\(tc.rate.label))\(nodeTag)"
                        : "LTC · Waiting for audio timecode\(nodeTag)…"
                )
            case .abletonLink:
                let bpm = linkLocked ? linkState.bpm : internalClock.bpm
                let beats = linkLocked ? linkState.beat : internalClock.beatsTotal
                let q = max(1.0, linkState.quantum)
                let beatPhase = beats - floor(beats)
                let barPhase = (beats / q) - floor(beats / q)
                let secs = beats * 60.0 / max(20.0, bpm)
                let tc = SMPTETimecode.from(seconds: max(0, secs + s.timecodeOffset), rate: .fps30)
                return Snapshot(
                    source: .abletonLink,
                    locked: linkLocked,
                    isPlaying: linkLocked ? linkState.isPlaying : internalClock.isPlaying,
                    bpm: bpm,
                    beats: beats,
                    beatPhase: beatPhase,
                    barPhase: barPhase,
                    timecode: tc,
                    timecodeSeconds: max(0, secs + s.timecodeOffset),
                    timecodeOffset: s.timecodeOffset,
                    lockTimeline: s.lockTimeline,
                    midiClockOut: s.midiClockOut,
                    ltcNodeName: s.ltcNodeName,
                    linkPeers: linkState.peers,
                    linkHelperRunning: linkState.helperRunning,
                    statusText: linkLocked
                        ? String(format: "Link · %.1f BPM · %d peer%@", bpm, linkState.peers, linkState.peers == 1 ? "" : "s")
                        : linkState.statusMessage
                )
            }
        }
    }
}
