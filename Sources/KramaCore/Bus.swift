import Foundation

/// The parameter bus (KRAMA_SPEC.md sections 6.4, 6.5): every control value has an address,
/// and patches carry one address's value to a node's setting each frame.
///
/// shortcut: values live in a dictionary read and written on the main thread. The spec asks
/// for lock-free slots; add them when MIDI and OSC write from their own threads (step 5).
public enum Bus {
    /// Full address of a node setting: `/node/<name>/<setting>`.
    public static func nodeAddress(_ node: String, _ setting: String) -> String { "/node/\(node)/\(setting)" }

    /// `/node/<name>/<setting>` split into its node name and setting; nil for other addresses.
    /// Node names may hold dots, spaces and slashes-free text; the setting is the last part.
    public static func nodeParts(_ address: String) -> (node: String, setting: String)? {
        guard address.hasPrefix("/node/") else { return nil }
        let rest = address.dropFirst("/node/".count)
        guard let slash = rest.lastIndex(of: "/"), slash != rest.startIndex else { return nil }
        let setting = rest[rest.index(after: slash)...]
        return setting.isEmpty ? nil : (String(rest[..<slash]), String(setting))
    }

    /// A typed address, full or dotted shorthand, as a full address. Shorthand matches the
    /// longest node name first (`clip.mov.opacity` is node `clip.mov`, setting `opacity`);
    /// `audio.<band>` means the first audio node; `midi.cc1`, `midi.ch2.cc74`, `midi.note60`,
    /// `midi.pitch` mean the first MIDI device (channel 1 unless named); `gamepad.lx` or
    /// `gamepad.pad1.lx` means a GameController control; `macro.<name>` means `/macro/<name>`;
    /// `lfo.<shape>[.<hz>]` is an LFO (1 Hz unless named); `clock.beat` and `clock.bar` are
    /// the clock; `osc.td.fader1` is `/osc/td/fader1` (write in full when a part holds a dot).
    public static func address(_ text: String, nodes: [String], audio: String?, midi: String? = nil, gamepad: String? = nil) throws -> String {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("/") { return text }
        if text == "clock.beat" || text == "clock.bar" {
            return "/time/clock/\(text.dropFirst("clock.".count))"
        }
        if ["time.seconds", "time.beats", "time.frame", "time.delta"].contains(text) {
            return "/time/master/\(text.dropFirst("time.".count))"
        }
        if let node = nodes.filter({ text.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) {
            return nodeAddress(node, String(text.dropFirst(node.count + 1)))
        }
        if text.hasPrefix("audio.") {
            guard let audio else { throw ConfigError(line: 0, message: "'\(text)': no audio pane is open; preview a sound file first") }
            return "/audio/\(audio)/\(text.dropFirst("audio.".count))"
        }
        if text.hasPrefix("midi.") {
            guard let midi else { throw ConfigError(line: 0, message: "'\(text)': no MIDI device is connected") }
            var parts = text.dropFirst("midi.".count).split(separator: ".").map(String.init)
            let channel = parts.first?.hasPrefix("ch") == true ? parts.removeFirst() : "ch1"
            guard parts.count == 1, Signals.midiControl(parts[0]) else {
                throw ConfigError(line: 0, message: "'\(text)': MIDI looks like midi.cc1, midi.ch2.cc74, midi.note60 or midi.pitch")
            }
            return "/midi/\(midi)/\(channel)/\(parts[0])"
        }
        if text.hasPrefix("gamepad.") {
            let parts = text.dropFirst("gamepad.".count).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 1, Signals.gamepadControl(parts[0]) {
                return "/gamepad/\(gamepad ?? "pad1")/\(parts[0])"
            }
            if parts.count == 2, !parts[0].isEmpty, !parts[0].contains(" "), !parts[0].contains("/"), Signals.gamepadControl(parts[1]) {
                return "/gamepad/\(parts[0])/\(parts[1])"
            }
            throw ConfigError(line: 0, message: "'\(text)': gamepad looks like gamepad.lx, gamepad.rt or gamepad.pad1.lx (\(Signals.gamepadControls.joined(separator: ", ")))")
        }
        if text.hasPrefix("macro.") {
            let name = String(text.dropFirst("macro.".count))
            guard !name.isEmpty, !name.contains(" "), !name.contains("/") else {
                throw ConfigError(line: 0, message: "'\(text)': a macro looks like macro.intensity (no spaces or slashes)")
            }
            return "/macro/\(name)"
        }
        if text.hasPrefix("lfo.") {
            let rest = text.dropFirst("lfo.".count)
            let shape = String(rest.prefix { $0 != "." })
            let hz = rest.count > shape.count ? String(rest.dropFirst(shape.count + 1)) : "1"
            guard Signals.lfoShapes.contains(shape), let rate = Double(hz), rate > 0 else {
                throw ConfigError(line: 0, message: "'\(text)': an LFO looks like lfo.sine or lfo.saw.0.5 (\(Signals.lfoShapes.joined(separator: ", ")); a speed in Hz above 0)")
            }
            return "/lfo/\(shape)/\(hz)"
        }
        if text.hasPrefix("clock.") {
            let field = String(text.dropFirst("clock.".count))
            guard ["beat", "bar"].contains(field) else { throw ConfigError(line: 0, message: "'\(text)': the clock has clock.beat and clock.bar") }
            return "/time/clock/\(field)"
        }
        if text.hasPrefix("time.") {
            let field = String(text.dropFirst("time.".count))
            guard ["seconds", "beats", "frame", "delta"].contains(field) else {
                throw ConfigError(line: 0, message: "'\(text)': engine time has time.seconds, time.beats, time.frame, or time.delta")
            }
            return "/time/master/\(field)"
        }
        if text.hasPrefix("osc.") {
            let path = text.dropFirst("osc.".count).split(separator: ".", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains(where: \.isEmpty) else {
                throw ConfigError(line: 0, message: "'\(text)': OSC looks like osc.td.fader1 (the address /td/fader1), or write /osc/td/fader1")
            }
            return "/osc/" + path.joined(separator: "/")
        }
        if text.hasPrefix("sig.") {
            let name = text.dropFirst("sig.".count).split(separator: ".").first.map(String.init) ?? ""
            guard !name.isEmpty else {
                throw ConfigError(line: 0, message: "'\(text)': signal node looks like sig.lfo1.out")
            }
            return "/sig/\(name)/out"
        }
        if text.hasPrefix("vision.") {
            let parts = text.dropFirst("vision.".count).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw ConfigError(line: 0, message: "'\(text)': vision tracker looks like vision.vision1.x")
            }
            return "/vision/track/\(parts[0])/\(parts[1])"
        }
        if text.hasPrefix("mqtt.") {
            let path = text.dropFirst("mqtt.".count).split(separator: ".", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains(where: \.isEmpty) else {
                throw ConfigError(line: 0, message: "'\(text)': MQTT looks like mqtt.studio.sensor1 (the topic studio/sensor1), or write /mqtt/studio/sensor1")
            }
            return "/mqtt/" + path.joined(separator: "/")
        }
        if text.hasPrefix("serial.") {
            let path = text.dropFirst("serial.".count).split(separator: ".", omittingEmptySubsequences: false)
            guard path.count >= 2, !path.contains(where: \.isEmpty) else {
                throw ConfigError(line: 0, message: "'\(text)': Serial looks like serial.usbmodem14101.a0 or serial.arduino.pot")
            }
            return "/serial/" + path.joined(separator: "/")
        }
        if text.hasPrefix("mcp.") {
            let path = text.dropFirst("mcp.".count).split(separator: ".", omittingEmptySubsequences: false)
            guard path.count >= 2, !path.contains(where: \.isEmpty) else {
                throw ConfigError(line: 0, message: "'\(text)': MCP bus address looks like mcp.<server>.<tool>")
            }
            return "/mcp/" + path.joined(separator: "/")
        }
        throw ConfigError(line: 0, message: "'\(text)' is not a node setting (like ripple.fs.strength) or a source (like audio.bass, midi.cc1, gamepad.lx, macro.intensity, osc.td.fader1, mqtt.studio.knob, serial.usbmodem.a0, lfo.sine, clock.beat)")
    }

    /// The device part of a `/midi/<device>/...` address.
    public static func midiDevice(_ address: String) -> String? {
        let parts = address.split(separator: "/")
        return parts.count >= 2 && parts[0] == "midi" ? String(parts[1]) : nil
    }

    /// The device part of a `/gamepad/<device>/<control>` address.
    public static func gamepadDevice(_ address: String) -> String? {
        let parts = address.split(separator: "/").map(String.init)
        return parts.count == 3 && parts[0] == "gamepad" && !parts[1].isEmpty && Signals.gamepadControl(parts[2]) ? parts[1] : nil
    }

    /// The name part of a `/macro/<name>` address, or nil for other addresses.
    public static func macroName(_ address: String) -> String? {
        guard address.hasPrefix("/macro/") else { return nil }
        let name = String(address.dropFirst("/macro/".count))
        return !name.isEmpty && !name.contains("/") && !name.contains(" ") ? name : nil
    }

    /// `source -> target`.
    public static func split(_ expression: String) throws -> (source: String, target: String) {
        let parts = expression.components(separatedBy: "->")
        guard parts.count == 2, !parts[0].trimmingCharacters(in: .whitespaces).isEmpty,
              !parts[1].trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ConfigError(line: 0, message: "a patch looks like 'audio.bass -> ripple.fs.strength'")
        }
        return (parts[0].trimmingCharacters(in: .whitespaces), parts[1].trimmingCharacters(in: .whitespaces))
    }
}

/// One patch: a source address's 0...1 value carried to a node setting.
public struct Patch: Sendable, Equatable {
    public var source: String
    /// A `/node/<name>/<setting>` address, or `/osc/<path>` to send the value out as OSC.
    public var target: String
    /// The part of the target's range the source sweeps; nil means all of it.
    public var range: ClosedRange<Double>?
    /// Applied as value^curve: 1 is straight, above 1 slow at first, below 1 fast at first.
    public var curve = 1.0
    /// Seconds to follow most of a change (0 follows at once).
    public var smooth = 0.0
    /// 1 - value.
    public var invert = false
    /// Second-order spring speed toward the target (0 is off).
    public var spring = 0.0
    /// Discrete quantization steps across 0...1 (0 or < 2 is off).
    public var quantize = 0
    /// Sample-and-hold interval in seconds (0 is off).
    public var hold = 0.0

    public init(source: String, target: String, range: ClosedRange<Double>? = nil, curve: Double = 1, smooth: Double = 0,
                invert: Bool = false, spring: Double = 0, quantize: Int = 0, hold: Double = 0) {
        self.source = source; self.target = target; self.range = range; self.curve = curve; self.smooth = smooth
        self.invert = invert; self.spring = spring; self.quantize = quantize; self.hold = hold
    }

    /// `audio.bass -> ripple.fs.strength range 0...0.02 smooth 0.1`, for `krm patches`.
    public var summary: String {
        var text = "\(source) -> \(target)"
        if let range { text += " range \(range.lowerBound)...\(range.upperBound)" }
        if curve != 1 { text += " curve \(curve)" }
        if smooth != 0 { text += " smooth \(smooth)" }
        if invert { text += " invert" }
        if spring != 0 { text += " spring \(spring)" }
        if quantize >= 2 { text += " quantize \(quantize)" }
        if hold != 0 { text += " hold \(hold)" }
        return text
    }
}

/// The patches, one per target, and each one's smoothed, sprung and held state between frames.
public struct PatchTable: Sendable {
    public private(set) var patches: [Patch] = []
    private var smoothed: [String: Double] = [:]
    private var springs: [String: (pos: Double, vel: Double)] = [:]
    private var held: [String: (value: Double, elapsed: Double)] = [:]

    public init() {}

    private mutating func clearState(for target: String) {
        smoothed[target] = nil
        springs[target] = nil
        held[target] = nil
    }

    public mutating func resetState() {
        smoothed.removeAll()
        springs.removeAll()
        held.removeAll()
    }

    /// Add a patch; one already on the same target is replaced.
    public mutating func add(_ patch: Patch) {
        patches.removeAll { $0.target == patch.target }
        clearState(for: patch.target)
        patches.append(patch)
    }

    /// Remove the patch on `target`; false when there is none.
    @discardableResult
    public mutating func remove(target: String) -> Bool {
        clearState(for: target)
        let before = patches.count
        patches.removeAll { $0.target == target }
        return patches.count != before
    }

    /// Drop every patch that reads from or writes to a node (it was closed).
    public mutating func removeNode(_ name: String) {
        let prefix = "/node/\(name)/"
        for patch in patches where patch.source.hasPrefix(prefix) || patch.target.hasPrefix(prefix) { clearState(for: patch.target) }
        patches.removeAll { $0.source.hasPrefix(prefix) || $0.target.hasPrefix(prefix) }
    }

    /// Drop every patch that reads from or writes to a deleted virtual macro.
    public mutating func removeMacro(_ name: String) {
        let address = "/macro/\(name)"
        for patch in patches where patch.source == address || patch.target == address { clearState(for: patch.target) }
        patches.removeAll { $0.source == address || $0.target == address }
    }

    /// A node was renamed: its addresses follow.
    public mutating func renameNode(_ old: String, to new: String) {
        let from = "/node/\(old)/", to = "/node/\(new)/"
        func moved(_ address: String) -> String { address.hasPrefix(from) ? to + address.dropFirst(from.count) : address }
        patches = patches.map { var p = $0; p.source = moved(p.source); p.target = moved(p.target); return p }
        smoothed = Dictionary(uniqueKeysWithValues: smoothed.map { (moved($0.key), $0.value) })
        springs = Dictionary(uniqueKeysWithValues: springs.map { (moved($0.key), $0.value) })
        held = Dictionary(uniqueKeysWithValues: held.map { (moved($0.key), $0.value) })
    }

    /// One frame: each target's shaped 0...1 value (invert, curve, hold, smoothing, spring,
    /// quantize over `seconds` since the last frame), read from `value(source)`. Patches
    /// targeting `/macro/` run first so downstream node patches see the updated macro in
    /// the same frame. A patch whose source has no value this frame is left out.
    public mutating func step(seconds: Double, unboundedSources: Set<String> = [], value: (String) -> Double?) -> [(patch: Patch, value: Double)] {
        var macroOverrides: [String: Double] = [:]
        var results = Array<(patch: Patch, value: Double)?>(repeating: nil, count: patches.count)
        let macroIndices = patches.indices.filter { patches[$0].target.hasPrefix("/macro/") }
        let otherIndices = patches.indices.filter { !patches[$0].target.hasPrefix("/macro/") }

        for index in macroIndices + otherIndices {
            let patch = patches[index]
            let raw = macroOverrides[patch.source] ?? value(patch.source)
            if patch.source.hasPrefix("/time/master/") || unboundedSources.contains(patch.source) {
                guard let unbounded = raw, unbounded.isFinite else { continue }
                results[index] = (patch, unbounded)
                continue
            }
            guard let rawVal = raw, rawVal.isFinite else { continue }
            var v = min(max(rawVal, 0), 1)
            if patch.invert { v = 1 - v }
            v = pow(v, max(patch.curve, 0.01))
            if patch.hold > 0 {
                if let h = held[patch.target] {
                    let next = h.elapsed + max(seconds, 0)
                    if next >= patch.hold {
                        held[patch.target] = (v, next.truncatingRemainder(dividingBy: patch.hold))
                    } else {
                        v = h.value
                        held[patch.target] = (h.value, next)
                    }
                } else {
                    held[patch.target] = (v, 0)
                }
            }
            if patch.smooth > 0 {
                if let last = smoothed[patch.target] {
                    v = last + (v - last) * (1 - exp(-max(seconds, 0) / patch.smooth))  // most of the way in `smooth` seconds
                }
                smoothed[patch.target] = v
            }
            if patch.spring > 0 {
                if var s = springs[patch.target] {
                    let dt = min(max(seconds, 0), 0.25)
                    if dt > 0 {
                        let omega = min(max(patch.spring, 0.05) * 10.0, 200.0)
                        let steps = max(1, Int(clampingRounded: ceil(dt * max(240.0, omega * 2.0)), to: 1...256))
                        let h = dt / Double(steps)
                        let zeta = 0.35
                        for _ in 0..<steps {
                            let accel = omega * omega * (v - s.pos) - 2 * zeta * omega * s.vel
                            s.vel += accel * h
                            s.pos += s.vel * h
                        }
                    }
                    if !s.pos.isFinite || !s.vel.isFinite {
                        s = (pos: v.finiteOr(0), vel: 0)
                    }
                    springs[patch.target] = s
                    v = s.pos.clampedFinite(to: 0...1)
                } else {
                    springs[patch.target] = (pos: v.clampedFinite(to: 0...1), vel: 0)
                }
            }
            if patch.quantize >= 2 {
                let steps = Double(patch.quantize - 1)
                v = min(max((v * steps).rounded() / steps, 0), 1)
            }
            if patch.target.hasPrefix("/macro/") {
                macroOverrides[patch.target] = v
            }
            results[index] = (patch, v)
        }
        return results.compactMap { $0 }
    }
}
