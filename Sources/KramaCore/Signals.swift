import Foundation

/// Sources computed from time (KRAMA_SPEC.md section 6.5): the clock and LFOs, all 0...1.
public enum Signals {
    public static let lfoShapes = ["sine", "triangle", "saw", "square", "random"]

    /// An LFO's value at `time` seconds: `shape` at `hz` cycles a second.
    public static func lfo(_ shape: String, hz: Double, time: Double) -> Double? {
        guard hz.isFinite, time.isFinite else { return nil }
        let safeHz = hz.clampedFinite(to: 0.0001...1000.0)
        let cycles = (time * safeHz).clampedFinite(to: -1e12...1e12)
        let phase = cycles - floor(cycles)
        switch shape {
        case "sine": return 0.5 - 0.5 * cos(2 * .pi * phase)  // starts at 0
        case "triangle": return phase < 0.5 ? phase * 2 : 2 - phase * 2
        case "saw": return phase
        case "square": return phase < 0.5 ? 1 : 0
        case "random":  // a new value each cycle, the same one all through it
            var x = UInt64(bitPattern: Int64(Int(clampingRounded: floor(cycles)))) &* 0x9E37_79B9_7F4A_7C15
            x ^= x >> 29; x &*= 0xBF58_476D_1CE4_E5B9; x ^= x >> 32
            return Double(x % 10_000) / 9_999
        default: return nil
        }
    }

    /// The clock at `time` seconds and `bpm`: `beat` rises 0...1 each beat, `bar` each 4 beats.
    public static func clock(_ field: String, bpm: Double, time: Double) -> Double? {
        let beats = time * bpm / 60
        switch field {
        case "beat": return beats - floor(beats)
        case "bar": return beats / 4 - floor(beats / 4)
        default: return nil
        }
    }

    /// `/lfo/<shape>/<hz>` or `/time/clock/<field>` read at `time`; nil for other addresses.
    public static func value(at address: String, time: Double, bpm: Double) -> Double? {
        let parts = address.split(separator: "/").map(String.init)
        if parts.count == 3, parts[0] == "lfo", let hz = Double(parts[2]) { return lfo(parts[1], hz: hz, time: time) }
        if parts.count == 3, parts[0] == "time", parts[1] == "clock" { return clock(parts[2], bpm: bpm, time: time) }
        return nil
    }

    /// `cc0`...`cc127`, `note0`...`note127` or `pitch`.
    public static func midiControl(_ name: String) -> Bool {
        if name == "pitch" { return true }
        for prefix in ["cc", "note"] where name.hasPrefix(prefix) {
            if let n = Int(name.dropFirst(prefix.count)), (0...127).contains(n) { return true }
        }
        return false
    }

    /// A MIDI device name as an address part: lower case, spaces as dashes, no slashes or dots.
    public static func midiName(_ name: String) -> String {
        let cleaned = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(cleaned).split(separator: "-").joined(separator: "-")
    }

    /// One MIDI channel message as an address under `/midi/<device>/` and a 0...1 value:
    /// control change, note on (velocity; note off and velocity 0 give 0), pitch bend.
    public static func midi(status: UInt8, _ data1: UInt8, _ data2: UInt8) -> (control: String, value: Double)? {
        let channel = "ch\(Int(status & 0x0F) + 1)"
        switch status & 0xF0 {
        case 0xB0: return ("\(channel)/cc\(data1)", Double(data2) / 127)
        case 0x90: return ("\(channel)/note\(data1)", Double(data2) / 127)
        case 0x80: return ("\(channel)/note\(data1)", 0)
        case 0xE0: return ("\(channel)/pitch", Double(Int(data2) << 7 | Int(data1)) / 16383)
        default: return nil
        }
    }

    public static let gamepadControls = [
        "lx", "ly", "rx", "ry", "dpad-x", "dpad-y",
        "lt", "rt", "lb", "rb", "a", "b", "x", "y", "l3", "r3",
        "up", "down", "left", "right"
    ]

    /// True if `name` is a supported gamepad control name.
    public static func gamepadControl(_ name: String) -> Bool {
        gamepadControls.contains(name)
    }

    /// Normalize a bipolar `-1...1` gamepad axis to `0...1`, applying an optional center deadzone (`0...0.4`).
    public static func gamepadAxis(_ v: Float, deadzone: Double = 0.0) -> Double {
        let x = Double(v)
        let dz = min(max(deadzone, 0.0), 0.4)
        if abs(x) <= dz { return 0.5 }
        let scaled = (abs(x) - dz) / max(1.0 - dz, 1e-6) * (x >= 0 ? 1.0 : -1.0)
        return min(max(0.5 + 0.5 * scaled, 0), 1)
    }
}
