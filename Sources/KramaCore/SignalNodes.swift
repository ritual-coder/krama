import Foundation

/// A 1D spread of `Double` values on `Signal` wires (vvvv gamma style: Phase 7.3).
public struct SignalSpread: Equatable, Sendable {
    public enum RecycleMode: String, Codable, CaseIterable, Sendable {
        case wrap, clamp, mirror
    }

    public var values: [Double]

    public init(_ values: [Double] = [0]) {
        self.values = values.isEmpty ? [0] : values
    }

    public var count: Int { values.count }
    public var scalar: Double { values.first ?? 0 }

    /// Index into the spread with vvvv-style slice recycling.
    public func slice(at index: Int, mode: RecycleMode = .wrap) -> Double {
        guard !values.isEmpty else { return 0 }
        let n = values.count
        switch mode {
        case .wrap:
            let m = ((index % n) + n) % n
            return values[m]
        case .clamp:
            return values[min(max(index, 0), n - 1)]
        case .mirror:
            guard n > 1 else { return values[0] }
            let period = 2 * (n - 1)
            let m = ((index % period) + period) % period
            return values[m < n ? m : period - m]
        }
    }

    /// Evenly spaced linear spread across `from...to`.
    public static func linear(from: Double = 0, to: Double = 1, count: Int) -> SignalSpread {
        let c = max(1, count)
        if c == 1 { return SignalSpread([from]) }
        let step = (to - from) / Double(c - 1)
        return SignalSpread((0..<c).map { from + Double($0) * step })
    }

    /// Circular / phase-stepped LFO spread.
    public static func lfoSpread(shape: String, hz: Double, time: Double, count: Int, phaseSpread: Double = 1.0) -> SignalSpread {
        let c = max(1, count)
        let vals = (0..<c).map { idx in
            let offsetSec = hz > 0 ? (Double(idx) / Double(c)) * phaseSpread / hz : 0
            return Signals.lfo(shape, hz: hz, time: time + offsetSec) ?? 0
        }
        return SignalSpread(vals)
    }

    /// Combine a scalar with an existing spread (`Cons`).
    public static func cons(_ head: Double, _ tail: SignalSpread) -> SignalSpread {
        SignalSpread([head] + tail.values)
    }

    /// Concatenate two spreads (`Concat`).
    public static func concat(_ a: SignalSpread, _ b: SignalSpread) -> SignalSpread {
        SignalSpread(a.values + b.values)
    }
}

/// Safe recursive-descent math expression evaluator for `math` nodes (`a`, `b`, `c`, `d`, `t`, `pi`).
public enum SignalMathExpr {
    public static func evaluate(_ expression: String, vars: [String: Double]) -> Double? {
        let tokens = tokenize(expression)
        guard !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens, vars: vars)
        guard let value = parser.parseExpression(), parser.isAtEnd, value.isFinite else { return nil }
        return value
    }

    private enum Token {
        case number(Double)
        case ident(String)
        case op(Character)
        case comma
        case lparen, rparen
    }

    private static func tokenize(_ s: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isNumber || (c == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var j = i
                var seenDot = false
                while j < chars.count && (chars[j].isNumber || (!seenDot && chars[j] == ".")) {
                    if chars[j] == "." { seenDot = true }
                    j += 1
                }
                if let n = Double(String(chars[i..<j])) { tokens.append(.number(n)) }
                i = j
                continue
            }
            if c.isLetter || c == "_" {
                var j = i
                while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") { j += 1 }
                tokens.append(.ident(String(chars[i..<j]).lowercased()))
                i = j
                continue
            }
            if c == "(" { tokens.append(.lparen) }
            else if c == ")" { tokens.append(.rparen) }
            else if c == "," { tokens.append(.comma) }
            else if "+-*/^".contains(c) { tokens.append(.op(c)) }
            else { return [] }
            i += 1
        }
        return tokens
    }

    private struct Parser {
        let tokens: [Token]
        let vars: [String: Double]
        var idx = 0
        var depth = 0

        var isAtEnd: Bool { idx >= tokens.count }

        mutating func parseExpression() -> Double? {
            guard depth < 64 else { return nil }
            depth += 1
            defer { depth -= 1 }
            return parseAddSub()
        }

        private mutating func parseAddSub() -> Double? {
            guard var lhs = parseMulDiv() else { return nil }
            while idx < tokens.count, case .op(let ch) = tokens[idx], ch == "+" || ch == "-" {
                idx += 1
                guard let rhs = parseMulDiv() else { return nil }
                lhs = ch == "+" ? lhs + rhs : lhs - rhs
            }
            return lhs
        }

        private mutating func parseMulDiv() -> Double? {
            guard var lhs = parseUnary() else { return nil }
            while idx < tokens.count, case .op(let ch) = tokens[idx], ch == "*" || ch == "/" {
                idx += 1
                guard let rhs = parseUnary() else { return nil }
                lhs = ch == "*" ? lhs * rhs : (abs(rhs) > 1e-9 ? lhs / rhs : 0)
            }
            return lhs
        }

        private mutating func parseUnary() -> Double? {
            guard depth < 64 else { return nil }
            depth += 1
            defer { depth -= 1 }
            if idx < tokens.count, case .op("-") = tokens[idx] {
                idx += 1
                return parseUnary().map { -$0 }
            }
            if idx < tokens.count, case .op("+") = tokens[idx] {
                idx += 1
                return parseUnary()
            }
            return parsePower()
        }

        private mutating func parsePower() -> Double? {
            guard let base = parsePrimary() else { return nil }
            if idx < tokens.count, case .op("^") = tokens[idx] {
                idx += 1
                guard let exp = parseUnary() else { return nil }
                return Foundation.pow(base, exp)
            }
            return base
        }

        private mutating func parsePrimary() -> Double? {
            guard idx < tokens.count else { return nil }
            switch tokens[idx] {
            case .number(let n):
                idx += 1
                return n
            case .lparen:
                idx += 1
                guard let v = parseExpression(), idx < tokens.count, case .rparen = tokens[idx] else { return nil }
                idx += 1
                return v
            case .ident(let name):
                idx += 1
                if idx < tokens.count, case .lparen = tokens[idx] {
                    idx += 1
                    var args: [Double] = []
                    if idx < tokens.count, case .rparen = tokens[idx] {
                        idx += 1
                    } else {
                        while true {
                            guard let arg = parseExpression() else { return nil }
                            args.append(arg)
                            if idx < tokens.count, case .comma = tokens[idx] { idx += 1; continue }
                            if idx < tokens.count, case .rparen = tokens[idx] { idx += 1; break }
                            return nil
                        }
                    }
                    return applyFunc(name, args)
                }
                if name == "pi" { return .pi }
                return vars[name] ?? 0
            default:
                return nil
            }
        }

        private func applyFunc(_ name: String, _ args: [Double]) -> Double? {
            switch (name, args.count) {
            case ("sin", 1): return Foundation.sin(args[0])
            case ("cos", 1): return Foundation.cos(args[0])
            case ("abs", 1): return Swift.abs(args[0])
            case ("sqrt", 1): return Foundation.sqrt(max(0, args[0]))
            case ("floor", 1): return Foundation.floor(args[0])
            case ("fract", 1): return args[0] - Foundation.floor(args[0])
            case ("min", 2): return Swift.min(args[0], args[1])
            case ("max", 2): return Swift.max(args[0], args[1])
            case ("pow", 2): return Foundation.pow(args[0], args[1])
            case ("clamp", 3): return Swift.min(Swift.max(args[0], args[1]), args[2])
            case ("mix", 3): return args[0] + (args[1] - args[0]) * args[2]
            default: return nil
            }
        }
    }
}

/// Lightweight Pure Data (`.pd`) text patch parser and evaluator (`osc~`, `phasor~`,
/// `metro`, `+~`, `*~`, `-~`, `/~`, `clip~`, `abs~`, `line~`, `inlet`, `outlet`, number).
public struct PdPatchModel: Sendable, Equatable {
    public struct ObjectNode: Sendable, Equatable {
        public let index: Int
        public let op: String
        public let args: [String]
    }
    public struct Connection: Sendable, Equatable {
        public let fromObj: Int, fromOutlet: Int
        public let toObj: Int, toInlet: Int
    }

    private struct PortKey: Hashable, Sendable {
        let toObj: Int
        let toInlet: Int
    }

    public let objects: [ObjectNode]
    public let connections: [Connection]
    private let inletSources: [PortKey: Int]

    public init(objects: [ObjectNode], connections: [Connection]) {
        self.objects = objects
        self.connections = connections
        var sources: [PortKey: Int] = [:]
        sources.reserveCapacity(connections.count)
        for c in connections {
            let key = PortKey(toObj: c.toObj, toInlet: c.toInlet)
            if sources[key] == nil {
                sources[key] = c.fromObj
            }
        }
        self.inletSources = sources
    }

    public static func parse(_ source: String) -> PdPatchModel {
        let joined = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
        let statements = joined.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var objs: [ObjectNode] = []
        var conns: [Connection] = []
        for stmt in statements where !stmt.isEmpty {
            let parts = stmt.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2, parts[0] == "#X" else { continue }
            switch parts[1] {
            case "obj", "floatatom", "msg":
                if parts[1] == "obj" && parts.count >= 5 {
                    let op = parts[4]
                    let args = Array(parts.dropFirst(5))
                    objs.append(ObjectNode(index: objs.count, op: op, args: args))
                } else if parts[1] == "floatatom" {
                    objs.append(ObjectNode(index: objs.count, op: "float", args: ["0"]))
                } else if parts[1] == "msg" && parts.count >= 5 {
                    objs.append(ObjectNode(index: objs.count, op: "float", args: [parts[4]]))
                }
            case "connect" where parts.count >= 6:
                if let f = Int(parts[2]), let fo = Int(parts[3]), let t = Int(parts[4]), let ti = Int(parts[5]) {
                    conns.append(Connection(fromObj: f, fromOutlet: fo, toObj: t, toInlet: ti))
                }
            default:
                break
            }
        }
        return PdPatchModel(objects: objs, connections: conns)
    }

    public func evaluate(time: Double, inlet: Double) -> Double {
        guard !objects.isEmpty else { return inlet }
        var outputs = [Int: Double](minimumCapacity: objects.count)
        // Topological sweep (at most object count iterations; stops early once converged).
        for sweep in 0..<max(1, objects.count) {
            var changed = false
            for obj in objects {
                func inVal(_ port: Int, default def: Double = 0) -> Double {
                    if let fromObj = inletSources[PortKey(toObj: obj.index, toInlet: port)],
                       let v = outputs[fromObj] {
                        return v
                    }
                    if port == 1, let arg0 = obj.args.first.flatMap(Double.init) { return arg0 }
                    if port == 0, let arg0 = obj.args.first.flatMap(Double.init) { return arg0 }
                    return def
                }
                let val: Double
                switch obj.op {
                case "inlet", "inlet~":
                    val = inlet
                case "float", "sig~":
                    val = obj.args.first.flatMap(Double.init) ?? inVal(0)
                case "phasor~":
                    let hz = max(0, inVal(0, default: 1))
                    let cyc = time * hz
                    val = cyc - floor(cyc)
                case "osc~":
                    let hz = max(0, inVal(0, default: 1))
                    val = 0.5 + 0.5 * sin(2 * .pi * time * hz)
                case "metro":
                    let ms = max(10, inVal(0, default: 500))
                    let cyc = (time * 1000.0) / ms
                    val = (cyc - floor(cyc)) < 0.15 ? 1 : 0
                case "+~", "+":
                    val = inVal(0) + inVal(1)
                case "-~", "-":
                    val = inVal(0) - inVal(1)
                case "*~", "*":
                    val = inVal(0) * inVal(1, default: 1)
                case "/~", "/":
                    let d = inVal(1, default: 1)
                    val = abs(d) > 1e-9 ? inVal(0) / d : 0
                case "abs~", "abs":
                    val = abs(inVal(0))
                case "clip~", "clip":
                    let lo = obj.args.count >= 1 ? (Double(obj.args[0]) ?? 0) : 0
                    let hi = obj.args.count >= 2 ? (Double(obj.args[1]) ?? 1) : 1
                    val = min(max(inVal(0), lo), hi)
                case "outlet", "outlet~":
                    val = inVal(0)
                default:
                    val = inVal(0)
                }
                let prev = outputs[obj.index]
                if prev != val && !(prev?.isNaN == true && val.isNaN) {
                    changed = true
                }
                outputs[obj.index] = val
            }
            if sweep > 0 && !changed { break }
        }
        if let outlet = objects.first(where: { $0.op == "outlet" || $0.op == "outlet~" }) {
            return outputs[outlet.index] ?? inlet
        }
        return outputs[objects.last!.index] ?? inlet
    }
}

/// Range remapping with optional clamping and shaping curves for the `map` signal node.
/// Adapted from Fabric's `NumberRemapNode.swift` (https://github.com/Fabric-Project/Fabric).
///
/// Copyright (c) 2025, Fabric (Anton Marini). BSD 3-Clause License.
/// Extended for Krama with non-linear curve shaping options.
public enum SignalRemap {
    public enum Curve: String, CaseIterable, Sendable {
        case linear
        case easeIn = "ease_in"
        case easeOut = "ease_out"
        case easeInOut = "ease_in_out"
        case smoothstep
        case power
        case exp
        case log
    }

    public static let curveNames: [String] = Curve.allCases.map(\.rawValue)

    /// Remaps `value` from `[inMin, inMax]` to `[outMin, outMax]`, with optional
    /// range clamping (handling inverted ranges like `inMin > inMax`) and curve shaping.
    public static func remap(
        _ value: Double,
        inMin: Double,
        inMax: Double,
        outMin: Double,
        outMax: Double,
        clamp: Bool = false,
        curve: Curve = .linear,
        exponent: Double = 2.0
    ) -> Double {
        let span = inMax - inMin
        guard abs(span) > 1e-12 else { return outMin }

        // Clamp to whichever endpoint is the lower / upper bound, so an
        // inverted range (inMin > inMax) still clamps sensibly (per Fabric NumberRemapNode).
        let clampedInput: Double
        if clamp {
            let lo = min(inMin, inMax)
            let hi = max(inMin, inMax)
            clampedInput = min(max(value, lo), hi)
        } else {
            clampedInput = value
        }

        let t = (clampedInput - inMin) / span
        let shaped = applyCurve(t, curve: curve, exponent: exponent)
        let result = outMin + (outMax - outMin) * shaped
        return result.isFinite ? result : outMin
    }

    public static func applyCurve(_ t: Double, curve: Curve, exponent: Double = 2.0) -> Double {
        let p = min(max(exponent, 0.05), 16.0)
        switch curve {
        case .linear:
            return t
        case .easeIn:
            return t < 0 ? -(t * t) : t * t
        case .easeOut:
            let u = 1.0 - t
            return 1.0 - (u < 0 ? -(u * u) : u * u)
        case .easeInOut:
            let u = min(max(t, 0.0), 1.0)
            return u < 0.5 ? 2.0 * u * u : 1.0 - 2.0 * (1.0 - u) * (1.0 - u)
        case .smoothstep:
            let u = min(max(t, 0.0), 1.0)
            return u * u * (3.0 - 2.0 * u)
        case .power:
            return t < 0 ? -Foundation.pow(-t, p) : Foundation.pow(t, p)
        case .exp:
            let k = p * 3.0
            let denom = Foundation.exp(k) - 1.0
            guard abs(denom) > 1e-12 else { return t }
            if t < 0 {
                return -((Foundation.exp(k * (-t)) - 1.0) / denom)
            }
            return (Foundation.exp(k * min(t, 8.0)) - 1.0) / denom
        case .log:
            let k = p * 9.0
            let denom = Foundation.log(1.0 + k)
            guard abs(denom) > 1e-12 else { return t }
            if t < 0 {
                return -(Foundation.log(1.0 + k * (-t)) / denom)
            }
            return Foundation.log(1.0 + k * t) / denom
        }
    }
}

/// Evaluates Phase 7.2 signal, spread, data, HTTP, and Pd nodes deterministically each frame.
public final class SignalNodeEngine: @unchecked Sendable {
    public static let signalNodeKinds: Set<String> = [
        "lfo", "envelope", "sequencer", "math", "map", "counter", "compare", "gate", "sample-hold", "delay", "smooth", "trigger", "clock", "time",
        "value", "random",
        "osc-out", "midi-out", "dmx",
        "spread", "data-table", "http", "pd"
    ]

    private struct CounterState {
        var value: Double
        var direction: Double
        var lastTrigger: Double
        var lastReset: Double
    }

    /// Per-node routed output latch for `gate` (adapted from Fabric `GateNode.swift`,
    /// Copyright (c) 2025, Fabric, BSD 3-Clause License — unselected branches freeze).
    private struct GateState {
        var branches: [Double] = [0, 0, 0, 0]
        var heldOut: Double = 0
    }

    /// Per-node latch for `sample-hold` (adapted from Fabric `SampleAndHoldNode.swift`,
    /// Copyright (c) 2025, Fabric (Anton Marini), BSD 3-Clause License).
    private struct SampleHoldState {
        var held: Double = 0
        var hasHeld: Bool = false
        var lastSample: Double = 0
        var lastReset: Double = 0
    }

    /// Fixed-capacity N-frame ring buffer for `delay` signal node.
    private struct DelayRingState {
        static let maxFrames = 600
        static let capacity = maxFrames + 1
        var buffer: [Double] = Array(repeating: 0, count: capacity)
        var writeIdx: Int = 0
        var filled: Int = 0
        var lastClear: Bool = false
    }

    private struct OSCOutState {
        var sender: OSCSender = OSCSender()
        var lastSentKey: String = ""
        var lastValue: Double? = nil
        var lastTriggerHigh: Bool = false
    }

    private struct MIDIOutState {
        var lastByte: Int? = nil
        var lastBend: UInt16? = nil
        var lastGateHigh: Bool = false
        var activeNote: (channel: Int, note: Int, destination: String)? = nil
    }

    private struct DMXOutState {
        var sender: ArtNetSender = ArtNetSender()
        var channels: [UInt8] = Array(repeating: 0, count: ArtNet.universeSize)
        var lastSendTime: Double = -1e9
    }

    public private(set) var outputs: [NodeID: Double] = [:]
    public private(set) var portOutputs: [NodeID: [String: Double]] = [:]
    public private(set) var spreads: [NodeID: SignalSpread] = [:]
    public private(set) var dataPreviews: [NodeID: String] = [:]
    public private(set) var pdSources: [NodeID: String] = [:]
    private var pdCache: [NodeID: (source: String, model: PdPatchModel)] = [:]
    private var smoothed: [NodeID: Double] = [:]
    private var envelopes: [NodeID: Double] = [:]
    private var lastTriggerIn: [NodeID: Double] = [:]
    private var triggerPulseUntil: [NodeID: Double] = [:]
    private var counters: [NodeID: CounterState] = [:]
    private var gates: [NodeID: GateState] = [:]
    private var sampleHolds: [NodeID: SampleHoldState] = [:]
    private var delays: [NodeID: DelayRingState] = [:]
    private var oscOuts: [NodeID: OSCOutState] = [:]
    private var midiOuts: [NodeID: MIDIOutState] = [:]
    private var dmxOuts: [NodeID: DMXOutState] = [:]
    private var sharedMIDIOutput: MIDIOutput?
    private var midiOutputInitFailed = false
    private var heldTimeValues: [NodeID: Double] = [:]
    private var randomTriggerStep: [NodeID: Int64] = [:]
    private var randomLastTrigger: [NodeID: Double] = [:]
    private var randomSmoothed: [NodeID: [Double]] = [:]
    private var httpFetched: [NodeID: (url: String, timestamp: Double, value: Double, preview: String)] = [:]
    private var httpInFlight: Set<NodeID> = []
    private let lock = NSLock()

    public init() {}

    public func setPdSource(_ source: String, for id: NodeID) {
        pdSources[id] = source
        pdCache[id] = nil
    }

    public func setExternalOutput(_ value: Double, for id: NodeID) {
        outputs[id] = value
    }

    public func setExternalPortOutputs(_ values: [String: Double], primary: Double, for id: NodeID) {
        outputs[id] = primary
        portOutputs[id] = values
    }

    public func setExternalDataPreview(_ text: String, for id: NodeID) {
        dataPreviews[id] = text
    }

    /// Pass-through helper for universal `MonitorNode`: mirrors upstream signal, port, spread,
    /// and formatted data payloads onto `dstID` without modifying the stream.
    public func copyOutputs(from srcID: NodeID, port srcPort: String? = nil, to dstID: NodeID) {
        if let srcPort, let portVal = outputValue(for: srcID, port: srcPort) {
            outputs[dstID] = portVal
        } else if let out = outputs[srcID] {
            outputs[dstID] = out
        } else {
            outputs.removeValue(forKey: dstID)
        }
        if let ports = portOutputs[srcID] {
            portOutputs[dstID] = ports
        } else {
            portOutputs.removeValue(forKey: dstID)
        }
        if let spread = spreads[srcID] {
            spreads[dstID] = spread
        } else {
            spreads.removeValue(forKey: dstID)
        }
        if let preview = dataPreviews[srcID] {
            dataPreviews[dstID] = preview
        } else {
            dataPreviews.removeValue(forKey: dstID)
        }
    }

    public func clearOutputs(for id: NodeID) {
        outputs.removeValue(forKey: id)
        portOutputs.removeValue(forKey: id)
        spreads.removeValue(forKey: id)
        dataPreviews.removeValue(forKey: id)
    }

    /// Reads a specific named signal output port on a signal/data node (e.g. `out`, `x`, `y`, `z`, `r`, `g`, `b`, `a`, `beats`, `beat_phase`, `bar_phase`, `beat`, `bar`, `pulse`).
    public func outputValue(for id: NodeID, port: String) -> Double? {
        if let named = portOutputs[id]?[port] { return named }
        switch port {
        case "x", "r": return spreads[id]?.values.first ?? outputs[id]
        case "y", "g": return spreads[id]?.values.dropFirst().first ?? outputs[id]
        case "z", "b": return spreads[id]?.values.dropFirst(2).first ?? outputs[id]
        case "a": return spreads[id]?.values.dropFirst(3).first ?? 1.0
        default: return outputs[id]
        }
    }

    public func resetState(for id: NodeID) {
        outputs[id] = nil
        portOutputs[id] = nil
        spreads[id] = nil
        dataPreviews[id] = nil
        pdSources[id] = nil
        pdCache[id] = nil
        smoothed[id] = nil
        envelopes[id] = nil
        lastTriggerIn[id] = nil
        triggerPulseUntil[id] = nil
        counters[id] = nil
        gates[id] = nil
        sampleHolds[id] = nil
        delays[id] = nil
        if let osc = oscOuts.removeValue(forKey: id) {
            osc.sender.close()
        }
        if let mo = midiOuts.removeValue(forKey: id), let active = mo.activeNote {
            sharedMIDIOutput?.sendNoteOff(channel: active.channel, note: active.note, destination: active.destination)
        }
        if let dmx = dmxOuts.removeValue(forKey: id) {
            dmx.sender.close()
        }
        heldTimeValues[id] = nil
        randomTriggerStep[id] = nil
        randomLastTrigger[id] = nil
        randomSmoothed[id] = nil
        lock.withLock {
            httpFetched[id] = nil
            httpInFlight.remove(id)
        }
    }

    /// Coerces a `value` node's stored `value` parameter when its `type` changes.
    public static func coercedValueParam(forType rawType: String, current: ParamValue?, min lo: Double = 0, max hi: Double = 1) -> ParamValue {
        switch rawType.lowercased() {
        case "int":
            if case .float(let v)? = current { return .float(v.rounded()) }
            if case .bool(let b)? = current { return .float(b ? 1 : 0) }
            if case .string(let s)? = current, let d = Double(s) { return .float(d.rounded()) }
            return .float(lo.rounded())
        case "bool":
            if case .bool(let b)? = current { return .bool(b) }
            if case .float(let v)? = current { return .bool(v >= 0.5) }
            if case .string(let s)? = current { return .bool(["true", "1", "on", "yes"].contains(s.lowercased())) }
            return .bool(false)
        case "color":
            if case .string(let s)? = current, let c = RGBColor(hex: s) { return .string(c.hex) }
            return .string("#FFFFFFFF")
        case "string":
            if case .string(let s)? = current { return .string(s) }
            if case .float(let v)? = current { return .string(String(format: "%.3g", v)) }
            if case .bool(let b)? = current { return .string(b ? "true" : "false") }
            return .string("")
        default: // float, vec2, vec3
            if case .float(let v)? = current { return .float(v) }
            if case .bool(let b)? = current { return .float(b ? 1 : 0) }
            if case .string(let s)? = current, let d = Double(s) { return .float(d) }
            return .float(lo + (hi - lo) * 0.5)
        }
    }

    public func paramSpecs(for kind: String, params: [String: ParamValue] = [:]) -> [ParamSpec] {
        switch kind {
        case "lfo":
            return [
                ParamSpec("shape", .choice(Signals.lfoShapes), "waveform shape", group: "Signal"),
                ParamSpec("rate", .number(0.01...20), "frequency in Hz", group: "Signal"),
                ParamSpec("amp", .number(0...1), "output amplitude", group: "Signal"),
                ParamSpec("offset", .number(0...1), "base DC offset", group: "Signal"),
            ]
        case "envelope":
            return [
                ParamSpec("input", .number(0...1), "input level", group: "Signal"),
                ParamSpec("attack", .number(0.001...2), "attack time (s)", group: "Signal"),
                ParamSpec("release", .number(0.005...5), "release time (s)", group: "Signal"),
                ParamSpec("gain", .number(0.1...4), "input gain", group: "Signal"),
            ]
        case "sequencer":
            return [
                ParamSpec("rate", .number(0.1...16), "steps per second", group: "Signal"),
                ParamSpec("step0", .number(0...1), "step 1 value", group: "Signal"),
                ParamSpec("step1", .number(0...1), "step 2 value", group: "Signal"),
                ParamSpec("step2", .number(0...1), "step 3 value", group: "Signal"),
                ParamSpec("step3", .number(0...1), "step 4 value", group: "Signal"),
                ParamSpec("step4", .number(0...1), "step 5 value", group: "Signal"),
                ParamSpec("step5", .number(0...1), "step 6 value", group: "Signal"),
                ParamSpec("step6", .number(0...1), "step 7 value", group: "Signal"),
                ParamSpec("step7", .number(0...1), "step 8 value", group: "Signal"),
            ]
        case "math":
            return [
                ParamSpec("op", .choice(["add", "sub", "mul", "div", "min", "max", "mix", "clamp", "sin", "pow", "expr"]),
                          "operation or expression", group: "Signal"),
                ParamSpec("expr", .text, "custom expression when Op = expr (vars: a, b, c, t, pi; funcs: sin, cos, abs, sqrt, floor, fract, min, max, pow, clamp, mix)", group: "Signal"),
                ParamSpec("a", .number(-10...10), "input A", group: "Signal"),
                ParamSpec("b", .number(-10...10), "input B", group: "Signal"),
                ParamSpec("c", .number(-10...10), "input C / mix factor", group: "Signal"),
            ]
        case "map":
            return [
                ParamSpec("in", .number(-10...10), "input value to remap (or wire `in` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("in_min", .number(-10...10), "input range start", group: "Range", step: 0.05, unbounded: true),
                ParamSpec("in_max", .number(-10...10), "input range end", group: "Range", step: 0.05, unbounded: true),
                ParamSpec("out_min", .number(-10...10), "output range start", group: "Range", step: 0.05, unbounded: true),
                ParamSpec("out_max", .number(-10...10), "output range end", group: "Range", step: 0.05, unbounded: true),
                ParamSpec("clamp", .bool, "clamp input to [in_min, in_max] instead of extrapolating", group: "Curve"),
                ParamSpec("curve", .choice(SignalRemap.curveNames), "response curve across the mapped range", group: "Curve"),
                ParamSpec("exponent", .number(0.1...8.0), "curve strength for power, exp, and log", group: "Curve", step: 0.05),
            ]
        case "counter":
            return [
                ParamSpec("trigger", .number(0...1), "trigger signal (counts on rising edge past threshold)", group: "Signal"),
                ParamSpec("reset", .bool, "reset count back to min (or wire `reset` port)", group: "Signal"),
                ParamSpec("min", .number(-100...100), "start / lower bound", group: "Range", step: 1, unbounded: true),
                ParamSpec("max", .number(-100...100), "upper bound", group: "Range", step: 1, unbounded: true),
                ParamSpec("step", .number(-16...16), "increment per trigger (negative counts down)", group: "Range", step: 1, unbounded: true),
                ParamSpec("mode", .choice(["wrap", "clamp", "ping_pong", "free"]), "behavior at bounds", group: "Range"),
                ParamSpec("threshold", .number(0.01...0.99), "rising-edge trigger threshold", group: "Signal", step: 0.05),
            ]
        case "compare":
            return [
                ParamSpec("op", .choice([">", ">=", "<", "<=", "==", "!="]), "comparison operator (A op B)", group: "Logic"),
                ParamSpec("a", .number(-10...10), "left operand A (or wire `a` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("b", .number(-10...10), "right operand B (or wire `b` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("epsilon", .number(0.0...1.0), "tolerance for == and !=", group: "Logic", step: 0.005),
            ]
        case "gate":
            return [
                ParamSpec("in", .number(-10...10), "input signal to route or gate (or wire `in` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("index", .number(0...3), "route index (0..3 in route mode; >= 0.5 opens in pass mode)", group: "Gate", step: 1, unbounded: true),
                ParamSpec("mode", .choice(["route", "pass"]), "route = 1-to-4 demux (Fabric GateNode); pass = open/close gate", group: "Gate"),
                ParamSpec("unselected", .choice(["freeze", "zero"]), "behavior of unselected outputs (freeze holds last value; zero drops to 0)", group: "Gate"),
                ParamSpec("wrap", .bool, "wrap route index modulo 4 instead of clamping", group: "Gate"),
            ]
        case "sample-hold":
            return [
                ParamSpec("in", .number(-10...10), "input value to sample (or wire `in` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("sample", .bool, "trigger sample (rising edge in edge mode; track while on in level mode)", group: "Sample"),
                ParamSpec("reset", .bool, "reset held value back to reset_value (or wire `reset` port)", group: "Sample"),
                ParamSpec("mode", .choice(["edge", "level"]), "edge = sample on rising trigger; level = track while high, hold when low (Fabric)", group: "Sample"),
                ParamSpec("reset_value", .number(-10...10), "output value after reset", group: "Sample", step: 0.01, unbounded: true),
                ParamSpec("threshold", .number(0.01...0.99), "trigger threshold for wired sample / reset ports", group: "Sample", step: 0.05),
            ]
        case "delay":
            return [
                ParamSpec("in", .number(-10...10), "input signal to delay (or wire `in` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("frames", .number(0...600), "delay length in frames (ring buffer up to 600 frames)", group: "Delay", step: 1),
                ParamSpec("feedback", .number(0...0.95), "echo feedback fed back into the ring buffer", group: "Delay", step: 0.01),
                ParamSpec("mix", .number(0...1), "dry/wet mix (1 = delayed only, 0.5 = dry + echo)", group: "Delay", step: 0.01),
                ParamSpec("clear", .bool, "clear the delay ring buffer to 0", group: "Delay"),
            ]
        case "smooth":
            return [
                ParamSpec("in", .number(0...1), "input signal", group: "Signal"),
                ParamSpec("smooth", .number(0...2), "smoothing seconds", group: "Signal"),
            ]
        case "trigger":
            return [
                ParamSpec("in", .number(0...1), "input signal", group: "Signal"),
                ParamSpec("threshold", .number(0...1), "trigger threshold", group: "Signal"),
                ParamSpec("hysteresis", .number(0...0.3), "hysteresis band", group: "Signal"),
                ParamSpec("edge", .choice(["rising", "falling", "both"]), "trigger edge", group: "Signal"),
                ParamSpec("pulse", .number(0.02...1.0), "pulse width (s)", group: "Signal"),
            ]
        case "clock":
            return [
                ParamSpec("mode", .choice(["beat", "bar", "pulse"]), "clock phase or gate", group: "Signal"),
                ParamSpec("mult", .number(0.25...8), "tempo multiplier", group: "Signal"),
            ]
        case "time":
            return [
                ParamSpec("mode", .choice(["seconds", "beats", "frames", "beat_phase", "bar_phase"]), "master clock output unit", group: "Signal"),
                ParamSpec("speed", .number(-10...10), "rate multiplier relative to Master Clock", group: "Signal"),
                ParamSpec("offset", .number(-100...100), "time offset added to output", group: "Signal", unbounded: true),
                ParamSpec("paused", .bool, "hold this Time node's current output value", group: "Signal"),
            ]
        case "value":
            let vType: String = {
                if case .string(let s)? = params["type"] { return s }
                return "Float"
            }()
            let rawMin: Double = { if case .float(let v)? = params["min"] { return v }; return 0.0 }()
            let rawMax: Double = { if case .float(let v)? = params["max"] { return v }; return 1.0 }()
            let lo = min(rawMin, rawMax)
            let hi = max(rawMin, rawMax) > lo ? max(rawMin, rawMax) : lo + 1.0
            var specs: [ParamSpec] = [
                ParamSpec("type", .choice(["Float", "Int", "Bool", "Vec2", "Vec3", "Color", "String"]),
                          "Constant value type", group: "Value"),
            ]
            switch vType.lowercased() {
            case "int":
                specs.append(ParamSpec("value", .number(lo...hi), "Integer output value", group: "Value", step: 1, unbounded: true))
                specs.append(ParamSpec("min", .number(-100...100), "Lower slider & MIDI/OSC bound", group: "Range", step: 1, unbounded: true))
                specs.append(ParamSpec("max", .number(-100...100), "Upper slider & MIDI/OSC bound", group: "Range", step: 1, unbounded: true))
            case "bool":
                specs.append(ParamSpec("value", .bool, "Boolean output value", group: "Value"))
            case "vec2":
                specs.append(ParamSpec("value_x", .number(lo...hi), "Vector X component", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("value_y", .number(lo...hi), "Vector Y component", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("min", .number(-100...100), "Lower slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
                specs.append(ParamSpec("max", .number(-100...100), "Upper slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
            case "vec3":
                specs.append(ParamSpec("value_x", .number(lo...hi), "Vector X component", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("value_y", .number(lo...hi), "Vector Y component", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("value_z", .number(lo...hi), "Vector Z component", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("min", .number(-100...100), "Lower slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
                specs.append(ParamSpec("max", .number(-100...100), "Upper slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
            case "color":
                specs.append(ParamSpec("value", .color, "RGBA color output (#RRGGBBAA)", group: "Value"))
            case "string":
                specs.append(ParamSpec("value", .text, "String output value", group: "Value"))
            default: // Float
                specs.append(ParamSpec("value", .number(lo...hi), "Float output value", group: "Value", step: 0.01, unbounded: true))
                specs.append(ParamSpec("min", .number(-100...100), "Lower slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
                specs.append(ParamSpec("max", .number(-100...100), "Upper slider & MIDI/OSC bound", group: "Range", step: 0.1, unbounded: true))
            }
            return specs
        case "random":
            return [
                ParamSpec("type", .choice(["Float", "Int", "Bool", "Vec2", "Vec3", "Color"]),
                          "Random output data type", group: "Random"),
                ParamSpec("mode", .choice(["Clock", "Trigger", "Static"]),
                          "Update trigger: Clock beat, incoming Trigger pulse, or Static seeded value", group: "Random"),
                ParamSpec("rate", .number(0.125...16.0), "Beats per random step in Clock mode", group: "Random", step: 0.125),
                ParamSpec("min", .number(-100...100), "Lower bound (-∞ to +∞)", group: "Random", step: 0.1, unbounded: true),
                ParamSpec("max", .number(-100...100), "Upper bound (-∞ to +∞)", group: "Random", step: 0.1, unbounded: true),
                ParamSpec("seed", .number(0...999999), "Deterministic PRNG seed (0 to 999999)", group: "Random", step: 1),
                ParamSpec("distribution", .choice(["Uniform", "Gaussian"]),
                          "Random distribution: Uniform or Gaussian bell curve", group: "Random"),
                ParamSpec("smooth", .number(0.0...1.0), "0.0 = instant sample-and-hold; > 0.0 = exponential glide", group: "Random", step: 0.01),
                ParamSpec("quantize", .number(0.0...100.0), "0.0 = continuous; > 0.0 snaps output to fixed increments", group: "Random", step: 0.05),
            ]
        case "spread":
            return [
                ParamSpec("mode", .choice(["linear", "lfo", "cons", "concat", "get_slice"]), "spread operator", group: "Spread"),
                ParamSpec("count", .number(1...32), "slice count", group: "Spread", step: 1),
                ParamSpec("from", .number(0...1), "start / cons value", group: "Spread"),
                ParamSpec("to", .number(0...1), "end value", group: "Spread"),
                ParamSpec("index", .number(0...31), "selected slice index", group: "Spread", step: 1),
                ParamSpec("recycle", .choice(["wrap", "clamp", "mirror"]), "slice index recycling", group: "Spread"),
                ParamSpec("rate", .number(0.05...10), "LFO spread speed (Hz)", group: "Spread"),
            ]
        case "data-table":
            return [
                ParamSpec("raw", .text, "CSV lines or JSON array/object; row & col select one cell to output as Signal + Data", group: "Data"),
                ParamSpec("row", .number(0...64), "row index", group: "Data", step: 1),
                ParamSpec("col", .number(0...16), "column index", group: "Data", step: 1),
            ]
        case "http":
            return [
                ParamSpec("url", .text, "HTTP or HTTPS endpoint returning JSON or a number", group: "Data"),
                ParamSpec("json_path", .text, "dot path inside JSON (e.g. rates.USD or data.0.value)", group: "Data"),
                ParamSpec("interval", .number(1...60), "poll interval (s)", group: "Data", step: 1),
            ]
        case "pd":
            return [
                ParamSpec("inlet", .number(0...1), "patch inlet~ signal", group: "Pd"),
            ]
        case "osc-out":
            return [
                ParamSpec("in", .number(-10...10), "signal value to send (or wire `in` port)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("host", .text, "destination IP or hostname (e.g. 127.0.0.1)", group: "OSC"),
                ParamSpec("port", .number(1024...65535), "destination UDP port", group: "OSC", step: 1),
                ParamSpec("address", .text, "OSC address pattern (e.g. /krama/out)", group: "OSC"),
                ParamSpec("type", .choice(["float", "int", "bool", "trigger"]), "OSC argument type", group: "OSC"),
                ParamSpec("on_change", .bool, "send UDP packets only when the value changes", group: "OSC"),
                ParamSpec("enabled", .bool, "enable UDP transmission", group: "OSC"),
            ]
        case "midi-out":
            return [
                ParamSpec("in", .number(0...1), "signal value (CC/pitch/program, or note/gate in note mode)", group: "Signal", step: 0.01, unbounded: true),
                ParamSpec("gate", .number(0...1), "note gate (>= 0.5 Note On, < 0.5 Note Off) in note mode", group: "Signal", step: 0.01),
                ParamSpec("destination", .text, "MIDI destination name (default `Krama Out` virtual port, `All`, or device substring)", group: "MIDI"),
                ParamSpec("mode", .choice(["cc", "note", "pitch", "program"]), "MIDI message type", group: "MIDI"),
                ParamSpec("channel", .number(1...16), "MIDI channel (1..16)", group: "MIDI", step: 1),
                ParamSpec("cc", .number(0...127), "CC controller number (0..127)", group: "MIDI", step: 1),
                ParamSpec("note", .number(0...127), "MIDI note number (60 = Middle C)", group: "MIDI", step: 1),
                ParamSpec("velocity", .number(1...127), "Note On velocity (1..127)", group: "MIDI", step: 1),
                ParamSpec("enabled", .bool, "enable CoreMIDI output", group: "MIDI"),
            ]
        case "dmx":
            return [
                ParamSpec("host", .text, "Art-Net target IP (e.g. 127.0.0.1, unicast node IP, or 255.255.255.255)", group: "Art-Net"),
                ParamSpec("port", .number(1024...65535), "Art-Net UDP port (standard: 6454)", group: "Art-Net", step: 1),
                ParamSpec("net", .number(0...127), "Art-Net Net (0..127)", group: "Art-Net", step: 1),
                ParamSpec("subnet", .number(0...15), "Art-Net Sub-Net (0..15)", group: "Art-Net", step: 1),
                ParamSpec("universe", .number(0...15), "Art-Net Universe (0..15)", group: "Art-Net", step: 1),
                ParamSpec("start_channel", .number(1...512), "1-based DMX start channel for `in` spread and ch1..ch4", group: "DMX", step: 1),
                ParamSpec("master", .number(0...1), "grand master dimmer scale (0..1)", group: "DMX", step: 0.01),
                ParamSpec("blackout", .bool, "zero all 512 DMX channels immediately", group: "DMX"),
                ParamSpec("ch1", .number(0...1), "channel +0 fader (0..1 -> 0..255)", group: "Channels", step: 0.01),
                ParamSpec("ch2", .number(0...1), "channel +1 fader (0..1 -> 0..255)", group: "Channels", step: 0.01),
                ParamSpec("ch3", .number(0...1), "channel +2 fader (0..1 -> 0..255)", group: "Channels", step: 0.01),
                ParamSpec("ch4", .number(0...1), "channel +3 fader (0..1 -> 0..255)", group: "Channels", step: 0.01),
                ParamSpec("rate_hz", .number(1...44), "max DMX refresh rate in Hz (up to 44 Hz)", group: "Art-Net", step: 1),
                ParamSpec("enabled", .bool, "enable Art-Net UDP transmission", group: "Art-Net"),
            ]
        default:
            return []
        }
    }

    public static func defaultParams(for kind: String) -> [String: ParamValue] {
        switch kind {
        case "lfo": return ["shape": .string("sine"), "rate": .float(0.5), "amp": .float(1), "offset": .float(0)]
        case "envelope": return ["input": .float(0), "attack": .float(0.02), "release": .float(0.25), "gain": .float(1)]
        case "sequencer":
            return ["rate": .float(2), "step0": .float(0.1), "step1": .float(0.3), "step2": .float(0.7), "step3": .float(0.5),
                    "step4": .float(0.9), "step5": .float(0.4), "step6": .float(0.8), "step7": .float(0.2)]
        case "math": return ["op": .string("add"), "a": .float(0.5), "b": .float(0.25), "c": .float(0.5), "expr": .string("(a + b) * 0.5")]
        case "map": return [
            "in": .float(0.0),
            "in_min": .float(0.0),
            "in_max": .float(1.0),
            "out_min": .float(0.0),
            "out_max": .float(1.0),
            "clamp": .bool(false),
            "curve": .string("linear"),
            "exponent": .float(2.0),
        ]
        case "counter": return [
            "trigger": .float(0.0),
            "reset": .bool(false),
            "min": .float(0.0),
            "max": .float(7.0),
            "step": .float(1.0),
            "mode": .string("wrap"),
            "threshold": .float(0.5),
        ]
        case "compare": return [
            "op": .string(">"),
            "a": .float(0.5),
            "b": .float(0.5),
            "epsilon": .float(0.001),
        ]
        case "gate": return [
            "in": .float(0.0),
            "index": .float(1.0),
            "mode": .string("route"),
            "unselected": .string("freeze"),
            "wrap": .bool(true),
        ]
        case "sample-hold": return [
            "in": .float(0.0),
            "sample": .bool(false),
            "reset": .bool(false),
            "mode": .string("edge"),
            "reset_value": .float(0.0),
            "threshold": .float(0.5),
        ]
        case "delay": return [
            "in": .float(0.0),
            "frames": .float(30.0),
            "feedback": .float(0.0),
            "mix": .float(1.0),
            "clear": .bool(false),
        ]
        case "smooth": return ["in": .float(0), "smooth": .float(0.2)]
        case "trigger": return ["in": .float(0), "threshold": .float(0.5), "hysteresis": .float(0.05), "edge": .string("rising"), "pulse": .float(0.12)]
        case "clock": return ["mode": .string("beat"), "mult": .float(1)]
        case "time": return ["mode": .string("seconds"), "speed": .float(1), "offset": .float(0), "paused": .bool(false)]
        case "value": return ["type": .string("Float"), "value": .float(0.5), "value_x": .float(0), "value_y": .float(0), "value_z": .float(0), "min": .float(0), "max": .float(1)]
        case "random": return ["type": .string("Float"), "mode": .string("Clock"), "rate": .float(1.0), "min": .float(0), "max": .float(1), "seed": .float(42), "distribution": .string("Uniform"), "smooth": .float(0), "quantize": .float(0)]
        case "spread": return ["mode": .string("lfo"), "count": .float(8), "from": .float(0), "to": .float(1), "index": .float(0), "recycle": .string("wrap"), "rate": .float(0.5)]
        case "data-table": return ["row": .float(0), "col": .float(0), "raw": .string("k,v\nbass,0.8\ntempo,0.5")]
        case "http": return ["interval": .float(5), "url": .string(""), "json_path": .string("")]
        case "pd": return ["inlet": .float(0)]
        case "osc-out": return [
            "in": .float(0),
            "host": .string("127.0.0.1"),
            "port": .float(9001),
            "address": .string("/krama/out"),
            "type": .string("float"),
            "on_change": .bool(true),
            "enabled": .bool(true),
        ]
        case "midi-out": return [
            "in": .float(0),
            "gate": .float(0),
            "destination": .string("Krama Out"),
            "mode": .string("cc"),
            "channel": .float(1),
            "cc": .float(1),
            "note": .float(60),
            "velocity": .float(100),
            "enabled": .bool(true),
        ]
        case "dmx": return [
            "host": .string("127.0.0.1"),
            "port": .float(Double(ArtNet.defaultPort)),
            "net": .float(0),
            "subnet": .float(0),
            "universe": .float(0),
            "start_channel": .float(1),
            "master": .float(1),
            "blackout": .bool(false),
            "ch1": .float(0),
            "ch2": .float(0),
            "ch3": .float(0),
            "ch4": .float(0),
            "rate_hz": .float(40),
            "enabled": .bool(true),
        ]
        default: return [:]
        }
    }

    public static func defaultPorts(for kind: String) -> (inputs: [Port], outputs: [Port]) {
        switch kind {
        case "lfo", "sequencer", "value":
            return ([], [Port("out", .signal)])
        case "clock":
            return ([], [Port("out", .signal), Port("beat", .signal), Port("bar", .signal), Port("pulse", .signal)])
        case "time":
            return ([], [Port("out", .signal), Port("beats", .signal), Port("beat_phase", .signal), Port("bar_phase", .signal)])
        case "random":
            return ([Port("trigger", .signal)], [Port("out", .signal)])
        case "counter":
            return ([Port("trigger", .signal), Port("reset", .signal)], [Port("out", .signal), Port("norm", .signal)])
        case "compare":
            return ([Port("a", .signal), Port("b", .signal)], [Port("out", .signal), Port("inv", .signal)])
        case "gate":
            return (
                [Port("in", .signal), Port("index", .signal)],
                [Port("out", .signal), Port("out0", .signal), Port("out1", .signal), Port("out2", .signal), Port("out3", .signal)]
            )
        case "sample-hold":
            return ([Port("in", .signal), Port("sample", .signal), Port("reset", .signal)], [Port("out", .signal)])
        case "delay":
            return ([Port("in", .signal), Port("frames", .signal)], [Port("out", .signal)])
        case "envelope", "map", "smooth", "trigger", "pd", "osc-out":
            return ([Port("in", .signal)], [Port("out", .signal)])
        case "midi-out":
            return ([Port("in", .signal), Port("gate", .signal)], [Port("out", .signal)])
        case "dmx":
            return (
                [Port("in", .signal), Port("ch1", .signal), Port("ch2", .signal), Port("ch3", .signal), Port("ch4", .signal)],
                [Port("out", .signal)]
            )
        case "math":
            return ([Port("a", .signal), Port("b", .signal), Port("c", .signal)], [Port("out", .signal)])
        case "spread":
            return ([Port("a", .signal), Port("b", .signal)], [Port("out", .signal), Port("data", .data)])
        case "data-table":
            return ([Port("row", .signal)], [Port("data", .data), Port("out", .signal)])
        case "http":
            return ([], [Port("data", .data), Port("out", .signal)])
        case "vision":
            return ([Port("in", .texture)], [Port("out", .texture), Port("x", .signal), Port("y", .signal), Port("vx", .signal), Port("vy", .signal), Port("mag", .signal)])
        default:
            return ([], [Port("out", .signal)])
        }
    }

    /// Dynamic output ports for typed signal nodes (`value`, `random`) when `type` is Vec2, Vec3, or Color.
    public static func outputPorts(for kind: String, params: [String: ParamValue]) -> [Port] {
        guard kind == "value" || kind == "random" else { return defaultPorts(for: kind).outputs }
        let rawType: String = {
            if case .string(let s)? = params["type"] { return s.lowercased() }
            return "float"
        }()
        switch rawType {
        case "vec2": return [Port("out", .signal), Port("x", .signal), Port("y", .signal)]
        case "vec3": return [Port("out", .signal), Port("x", .signal), Port("y", .signal), Port("z", .signal)]
        case "color": return [Port("out", .signal), Port("r", .signal), Port("g", .signal), Port("b", .signal), Port("a", .signal)]
        default: return [Port("out", .signal)]
        }
    }

    /// Evaluate all signal/data nodes in topological order and return `(nodeID, scalarValue)` map.
    @discardableResult
    public func evaluate(graph: GraphSnapshot, time: Double, dt: Double, bpm: Double, frameIndex: Int64 = 0, bypassed: Set<NodeID> = [], paramOverrides: [NodeID: [String: ParamValue]] = [:]) -> [NodeID: Double] {
        let signalIDs = graph.nodes.values.filter { Self.signalNodeKinds.contains($0.kind) }.map(\.id)
        let order = graph.evaluationOrder(for: signalIDs)

        for id in order {
            guard let rec = graph.nodes[id], Self.signalNodeKinds.contains(rec.kind) else { continue }
            let overrides = paramOverrides[id]
            func paramVal(_ key: String) -> ParamValue? { overrides?[key] ?? rec.params[key] }
            if bypassed.contains(id) {
                let firstInput = graph.wires.first(where: { $0.to == id }).flatMap { outputs[$0.from] } ?? 0
                outputs[id] = firstInput
                continue
            }

            func wiredScalar(_ port: String, fallbackParam: String? = nil, default def: Double = 0) -> Double {
                if let w = graph.wires.first(where: { $0.to == id && $0.toPort == port }),
                   let val = outputValue(for: w.from, port: w.fromPort) {
                    return val
                }
                if let fallbackParam, case .float(let v)? = paramVal(fallbackParam) { return v }
                return def
            }
            func floatParam(_ key: String, _ def: Double) -> Double {
                if case .float(let v)? = paramVal(key) { return v }
                if case .int(let v)? = paramVal(key) { return Double(v) }
                return def
            }
            func strParam(_ key: String, _ def: String) -> String {
                if case .string(let s)? = paramVal(key) { return s }
                return def
            }
            func boolParam(_ key: String, _ def: Bool) -> Bool {
                if case .bool(let b)? = paramVal(key) { return b }
                if case .float(let v)? = paramVal(key) { return v >= 0.5 }
                if case .int(let v)? = paramVal(key) { return v != 0 }
                return def
            }

            let clamped: Double
            switch rec.kind {
            case "lfo":
                let shape = strParam("shape", "sine")
                let rate = max(0.001, floatParam("rate", 0.5))
                let amp = floatParam("amp", 1)
                let offset = floatParam("offset", 0)
                let raw = Signals.lfo(shape, hz: rate, time: time) ?? 0
                clamped = min(max(offset + raw * amp, 0), 1)

            case "envelope":
                let x = min(max(wiredScalar("in", fallbackParam: "input", default: 0) * floatParam("gain", 1), 0), 1)
                let prev = envelopes[id] ?? x
                let tc = x >= prev ? max(0.001, floatParam("attack", 0.02)) : max(0.001, floatParam("release", 0.25))
                let alpha = dt > 0 ? 1 - exp(-dt / tc) : 1
                let next = prev + (x - prev) * alpha
                envelopes[id] = next
                clamped = min(max(next, 0), 1)

            case "sequencer":
                let rate = max(0.05, floatParam("rate", 2))
                let stepIdx = Int(clampingRounded: floor(time * rate)) % 8
                clamped = min(max(floatParam("step\(stepIdx)", 0.5), 0), 1)

            case "math":
                let op = strParam("op", "add")
                let a = wiredScalar("a", fallbackParam: "a", default: 0.5)
                let b = wiredScalar("b", fallbackParam: "b", default: 0.25)
                let c = wiredScalar("c", fallbackParam: "c", default: 0.5)
                let res: Double
                switch op {
                case "add": res = a + b
                case "sub": res = a - b
                case "mul": res = a * b
                case "div": res = abs(b) > 1e-9 ? a / b : 0
                case "min": res = min(a, b)
                case "max": res = max(a, b)
                case "mix": res = a + (b - a) * c
                case "clamp": res = min(max(a, min(b, c)), max(b, c))
                case "sin": res = 0.5 + 0.5 * sin(a * 2 * .pi)
                case "pow": res = pow(max(0, a), max(0.01, b))
                case "expr":
                    res = SignalMathExpr.evaluate(strParam("expr", "a"), vars: ["a": a, "b": b, "c": c, "t": time]) ?? a
                default: res = a
                }
                clamped = min(max(res, 0), 1)

            case "map":
                let x = wiredScalar("in", fallbackParam: "in", default: 0)
                let inMin = floatParam("in_min", 0)
                let inMax = floatParam("in_max", 1)
                let outMin = floatParam("out_min", 0)
                let outMax = floatParam("out_max", 1)
                let shouldClamp = boolParam("clamp", false)
                let curve = SignalRemap.Curve(rawValue: strParam("curve", "linear").lowercased()) ?? .linear
                let exponent = floatParam("exponent", 2.0)
                let mapped = SignalRemap.remap(
                    x,
                    inMin: inMin,
                    inMax: inMax,
                    outMin: outMin,
                    outMax: outMax,
                    clamp: shouldClamp,
                    curve: curve,
                    exponent: exponent
                )
                clamped = mapped
                dataPreviews[id] = String(format: "%.3f", mapped)

            case "counter":
                let rawMin = floatParam("min", 0)
                let rawMax = floatParam("max", 7)
                let lo = min(rawMin, rawMax)
                let hi = max(rawMin, rawMax)
                let step = floatParam("step", 1)
                let mode = strParam("mode", "wrap").lowercased()
                let threshold = min(max(floatParam("threshold", 0.5), 0.01), 0.99)
                let trigIn = wiredScalar("trigger", fallbackParam: "trigger", default: 0)
                let resetWired = graph.wires.contains(where: { $0.to == id && $0.toPort == "reset" })
                let resetIn = resetWired ? wiredScalar("reset", default: 0) : (boolParam("reset", false) ? 1.0 : 0.0)

                var st = counters[id] ?? CounterState(value: lo, direction: 1, lastTrigger: trigIn, lastReset: resetIn)
                let resetRising = st.lastReset < threshold && resetIn >= threshold
                let trigRising = st.lastTrigger < threshold && trigIn >= threshold
                st.lastReset = resetIn
                st.lastTrigger = trigIn

                if resetRising {
                    st.value = lo
                    st.direction = 1
                } else if trigRising {
                    let next = st.value + step * st.direction
                    switch mode {
                    case "clamp":
                        st.value = min(max(next, lo), hi)
                    case "ping_pong":
                        if next > hi + 1e-9 {
                            st.direction = -st.direction
                            st.value = max(lo, hi - (next - hi))
                        } else if next < lo - 1e-9 {
                            st.direction = -st.direction
                            st.value = min(hi, lo + (lo - next))
                        } else {
                            st.value = next
                        }
                    case "free":
                        st.value = next
                    default: // wrap
                        if next > hi + 1e-9 {
                            st.value = lo
                        } else if next < lo - 1e-9 {
                            st.value = hi
                        } else {
                            st.value = next
                        }
                    }
                }
                counters[id] = st
                let span = hi - lo
                let norm = span > 1e-9 ? min(max((st.value - lo) / span, 0), 1) : 0
                portOutputs[id] = ["out": st.value, "norm": norm]
                dataPreviews[id] = abs(st.value - st.value.rounded()) < 1e-6
                    ? "\(Int(st.value.rounded()))"
                    : String(format: "%.2f", st.value)
                clamped = st.value

            case "compare":
                let a = wiredScalar("a", fallbackParam: "a", default: 0.5)
                let b = wiredScalar("b", fallbackParam: "b", default: 0.5)
                let op = strParam("op", ">")
                let eps = max(0, floatParam("epsilon", 0.001))
                let passed: Bool
                switch op {
                case ">":  passed = a > b
                case ">=": passed = a >= b
                case "<":  passed = a < b
                case "<=": passed = a <= b
                case "==": passed = abs(a - b) <= eps
                case "!=": passed = abs(a - b) > eps
                default:   passed = a > b
                }
                let outVal = passed ? 1.0 : 0.0
                let invVal = passed ? 0.0 : 1.0
                portOutputs[id] = ["out": outVal, "inv": invVal]
                dataPreviews[id] = passed ? "TRUE (1)" : "FALSE (0)"
                clamped = outVal

            case "gate":
                let inVal = wiredScalar("in", fallbackParam: "in", default: 0)
                let rawIdx = wiredScalar("index", fallbackParam: "index", default: 1)
                let mode = strParam("mode", "route").lowercased()
                let zeroUnselected = strParam("unselected", "freeze").lowercased() == "zero"
                let wrap = boolParam("wrap", true)
                var gs = gates[id] ?? GateState()
                let branchCount = gs.branches.count
                let primaryOut: Double

                if mode == "pass" {
                    let isOpen = rawIdx >= 0.5
                    let activeBranch = isOpen ? 1 : 0
                    if zeroUnselected {
                        gs.branches = [0, 0, 0, 0]
                    }
                    gs.branches[activeBranch] = inVal
                    if isOpen {
                        gs.heldOut = inVal
                        primaryOut = inVal
                    } else {
                        primaryOut = zeroUnselected ? 0.0 : gs.heldOut
                    }
                    dataPreviews[id] = isOpen
                        ? String(format: "OPEN: %.3f", primaryOut)
                        : String(format: "SHUT: %.3f", primaryOut)
                } else {
                    // Fabric GateNode semantics: route single input to selected output branch;
                    // unselected branches freeze (default) or zero out.
                    let i = Int(rawIdx.rounded())
                    let sel = wrap ? ((i % branchCount) + branchCount) % branchCount : min(max(i, 0), branchCount - 1)
                    if zeroUnselected {
                        gs.branches = [0, 0, 0, 0]
                    }
                    gs.branches[sel] = inVal
                    gs.heldOut = inVal
                    primaryOut = inVal
                    dataPreviews[id] = String(format: "out%d: %.3f", sel, inVal)
                }
                gates[id] = gs
                portOutputs[id] = [
                    "out": primaryOut,
                    "out0": gs.branches[0],
                    "out1": gs.branches[1],
                    "out2": gs.branches[2],
                    "out3": gs.branches[3],
                ]
                clamped = primaryOut

            case "sample-hold":
                let inVal = wiredScalar("in", fallbackParam: "in", default: 0)
                let threshold = min(max(floatParam("threshold", 0.5), 0.01), 0.99)
                let resetVal = floatParam("reset_value", 0)
                let mode = strParam("mode", "edge").lowercased()
                let sampleWired = graph.wires.contains(where: { $0.to == id && $0.toPort == "sample" })
                let resetWired = graph.wires.contains(where: { $0.to == id && $0.toPort == "reset" })
                let sampleIn = sampleWired ? wiredScalar("sample", default: 0) : (boolParam("sample", false) ? 1.0 : 0.0)
                let resetIn = resetWired ? wiredScalar("reset", default: 0) : (boolParam("reset", false) ? 1.0 : 0.0)

                var sh = sampleHolds[id] ?? SampleHoldState(held: resetVal, hasHeld: false, lastSample: 0, lastReset: 0)
                let sampleHigh = sampleIn >= threshold
                let resetHigh = resetIn >= threshold
                let sampleRising = sh.lastSample < threshold && sampleHigh
                let resetRising = sh.lastReset < threshold && resetHigh
                sh.lastSample = sampleIn
                sh.lastReset = resetIn

                if resetRising || (mode == "level" && resetHigh) {
                    sh.held = resetVal
                    sh.hasHeld = false
                } else if mode == "level" {
                    if sampleHigh {
                        sh.held = inVal
                        sh.hasHeld = true
                    }
                } else if sampleRising {
                    sh.held = inVal
                    sh.hasHeld = true
                }
                sampleHolds[id] = sh
                dataPreviews[id] = sh.hasHeld
                    ? String(format: "HOLD %.3f", sh.held)
                    : String(format: "— %.3f", sh.held)
                clamped = sh.held

            case "delay":
                let inVal = wiredScalar("in", fallbackParam: "in", default: 0)
                let rawFrames = wiredScalar("frames", fallbackParam: "frames", default: 30)
                let d = min(max(Int(rawFrames.rounded()), 0), DelayRingState.maxFrames)
                let feedback = min(max(floatParam("feedback", 0), 0), 0.95)
                let mix = min(max(floatParam("mix", 1), 0), 1)
                let clearNow = boolParam("clear", false)

                var ring = delays[id] ?? DelayRingState()
                if clearNow && !ring.lastClear {
                    ring.buffer = Array(repeating: 0, count: DelayRingState.capacity)
                    ring.writeIdx = 0
                    ring.filled = 0
                }
                ring.lastClear = clearNow

                let delayed: Double
                if d == 0 {
                    delayed = inVal
                } else if ring.filled < d {
                    delayed = 0
                } else {
                    let readIdx = (ring.writeIdx - d + DelayRingState.capacity) % DelayRingState.capacity
                    delayed = ring.buffer[readIdx]
                }

                let writeVal = inVal + delayed * feedback
                ring.buffer[ring.writeIdx] = writeVal.isFinite ? writeVal : 0
                ring.writeIdx = (ring.writeIdx + 1) % DelayRingState.capacity
                ring.filled = min(ring.filled + 1, DelayRingState.capacity)
                delays[id] = ring

                let outVal = inVal * (1.0 - mix) + delayed * mix
                dataPreviews[id] = String(format: "%df · %.3f", d, outVal)
                clamped = outVal

            case "osc-out":
                let inVal = wiredScalar("in", fallbackParam: "in", default: 0)
                let host = strParam("host", "127.0.0.1").trimmingCharacters(in: .whitespacesAndNewlines)
                let portInt = min(max(Int(floatParam("port", 9001).rounded()), 1), 65535)
                let port = UInt16(portInt)
                let rawAddr = strParam("address", "/krama/out").trimmingCharacters(in: .whitespacesAndNewlines)
                let addr = rawAddr.isEmpty ? "/krama/out" : (rawAddr.hasPrefix("/") ? rawAddr : "/\(rawAddr)")
                let valType = OSCSender.ValueType(rawValue: strParam("type", "float").lowercased()) ?? .float
                let onChange = boolParam("on_change", true)
                let enabled = boolParam("enabled", true)

                var st = oscOuts[id] ?? OSCOutState()
                let routeKey = "\(host):\(port)\(addr):\(valType.rawValue)"
                if enabled && !host.isEmpty {
                    switch valType {
                    case .trigger:
                        let high = inVal >= 0.5
                        let rising = !st.lastTriggerHigh && high
                        st.lastTriggerHigh = high
                        if rising {
                            st.sender.send(address: addr, value: 1.0, type: .trigger, host: host, port: port)
                        }
                        dataPreviews[id] = "\(host):\(port) \(addr) [trig]"
                    default:
                        let changed = st.lastSentKey != routeKey
                            || st.lastValue == nil
                            || abs((st.lastValue ?? 0) - inVal) > 1e-6
                        if !onChange || changed {
                            st.sender.send(address: addr, value: inVal, type: valType, host: host, port: port)
                            st.lastSentKey = routeKey
                            st.lastValue = inVal
                        }
                        dataPreviews[id] = String(format: "%@:%d %@ = %.3f", host, portInt, addr, inVal)
                    }
                } else {
                    dataPreviews[id] = "OFF (\(host):\(portInt))"
                }
                oscOuts[id] = st
                clamped = inVal

            case "midi-out":
                let inVal = wiredScalar("in", fallbackParam: "in", default: 0)
                let gateWired = graph.wires.contains(where: { $0.to == id && $0.toPort == "gate" })
                let gateVal = gateWired ? wiredScalar("gate", default: 0) : floatParam("gate", 0)
                let dest = strParam("destination", "Krama Out").trimmingCharacters(in: .whitespacesAndNewlines)
                let mode = strParam("mode", "cc").lowercased()
                let channel = min(max(Int(floatParam("channel", 1).rounded()), 1), 16)
                let ccNum = min(max(Int(floatParam("cc", 1).rounded()), 0), 127)
                let baseNote = min(max(Int(floatParam("note", 60).rounded()), 0), 127)
                let vel = UInt8(min(max(Int(floatParam("velocity", 100).rounded()), 1), 127))
                let enabled = boolParam("enabled", true)

                if sharedMIDIOutput == nil && !midiOutputInitFailed {
                    do {
                        sharedMIDIOutput = try MIDIOutput()
                    } catch {
                        midiOutputInitFailed = true
                    }
                }

                var ms = midiOuts[id] ?? MIDIOutState()
                let targetDest = dest.isEmpty ? "Krama Out" : dest

                func releaseActiveNoteIfNeeded() {
                    if let active = ms.activeNote {
                        sharedMIDIOutput?.sendNoteOff(channel: active.channel, note: active.note, destination: active.destination)
                        ms.activeNote = nil
                    }
                }

                if !enabled || sharedMIDIOutput == nil {
                    releaseActiveNoteIfNeeded()
                    ms.lastGateHigh = false
                    dataPreviews[id] = sharedMIDIOutput == nil ? "MIDI unavailable" : "OFF"
                } else {
                    switch mode {
                    case "note":
                        let gateSig = gateWired ? gateVal : inVal
                        let gateHigh = gateSig >= 0.5
                        let noteToPlay: Int = {
                            if gateWired {
                                if inVal > 1.0 {
                                    return min(max(Int(inVal.rounded()), 0), 127)
                                }
                                return min(max(baseNote + Int((min(max(inVal, 0), 1) * 24.0).rounded()), 0), 127)
                            }
                            return baseNote
                        }()
                        if gateHigh && !ms.lastGateHigh {
                            releaseActiveNoteIfNeeded()
                            sharedMIDIOutput?.sendNoteOn(channel: channel, note: noteToPlay, velocity: vel, destination: targetDest)
                            ms.activeNote = (channel, noteToPlay, targetDest)
                        } else if !gateHigh && ms.lastGateHigh {
                            releaseActiveNoteIfNeeded()
                        }
                        ms.lastGateHigh = gateHigh
                        dataPreviews[id] = "ch\(channel) N\(ms.activeNote?.note ?? noteToPlay) \(ms.activeNote != nil ? "ON" : "off")"

                    case "pitch":
                        releaseActiveNoteIfNeeded()
                        let unit = min(max(inVal, 0), 1)
                        let bend = UInt16(min(max(Int((unit * 16_383.0).rounded()), 0), 16_383))
                        if ms.lastBend != bend {
                            sharedMIDIOutput?.sendPitchBend(channel: channel, value14Bit: bend, destination: targetDest)
                            ms.lastBend = bend
                        }
                        dataPreviews[id] = "ch\(channel) Bend \(bend)"

                    case "program":
                        releaseActiveNoteIfNeeded()
                        let rawPgm = inVal > 1.0 ? inVal : (min(max(inVal, 0), 1) * 127.0)
                        let pgm = min(max(Int(rawPgm.rounded()), 0), 127)
                        if ms.lastByte != pgm {
                            sharedMIDIOutput?.sendProgramChange(channel: channel, program: UInt8(pgm), destination: targetDest)
                            ms.lastByte = pgm
                        }
                        dataPreviews[id] = "ch\(channel) Pgm \(pgm)"

                    default: // cc
                        releaseActiveNoteIfNeeded()
                        let rawCC = inVal > 1.0 ? inVal : (min(max(inVal, 0), 1) * 127.0)
                        let byte = min(max(Int(rawCC.rounded()), 0), 127)
                        if ms.lastByte != byte {
                            sharedMIDIOutput?.sendCC(channel: channel, cc: ccNum, value: UInt8(byte), destination: targetDest)
                            ms.lastByte = byte
                        }
                        dataPreviews[id] = "ch\(channel) CC\(ccNum)=\(byte)"
                    }
                }
                midiOuts[id] = ms
                clamped = inVal

            case "dmx":
                let host = strParam("host", "127.0.0.1").trimmingCharacters(in: .whitespacesAndNewlines)
                let portInt = min(max(Int(floatParam("port", Double(ArtNet.defaultPort)).rounded()), 1), 65535)
                let port = UInt16(portInt)
                let net = min(max(Int(floatParam("net", 0).rounded()), 0), 127)
                let subnet = min(max(Int(floatParam("subnet", 0).rounded()), 0), 15)
                let universe = min(max(Int(floatParam("universe", 0).rounded()), 0), 15)
                let startCh = min(max(Int(floatParam("start_channel", 1).rounded()), 1), ArtNet.universeSize) - 1
                let master = min(max(floatParam("master", 1), 0), 1)
                let blackout = boolParam("blackout", false)
                let rateHz = min(max(floatParam("rate_hz", 40), 1), 44)
                let enabled = boolParam("enabled", true)

                var dmx = dmxOuts[id] ?? DMXOutState()
                var frame = [UInt8](repeating: 0, count: ArtNet.universeSize)

                func toDMXByte(_ v: Double) -> UInt8 {
                    guard v.isFinite else { return 0 }
                    let scaled = (v > 1.0 ? min(max(v, 0), 255) : min(max(v, 0), 1) * 255.0) * master
                    return UInt8(min(max(Int(scaled.rounded()), 0), 255))
                }

                var primaryOut: Double = 0
                if !blackout {
                    // 1) Spread or scalar wired into `in` populates consecutive channels from start_channel.
                    if let inWire = graph.wires.first(where: { $0.to == id && $0.toPort == "in" }) {
                        if let spread = spreads[inWire.from], !spread.values.isEmpty {
                            for (offset, v) in spread.values.enumerated() where startCh + offset < ArtNet.universeSize {
                                frame[startCh + offset] = toDMXByte(v)
                            }
                            primaryOut = spread.scalar
                        } else if let v = outputValue(for: inWire.from, port: inWire.fromPort) {
                            frame[startCh] = toDMXByte(v)
                            primaryOut = v
                        }
                    }

                    // 2) Direct ch1..ch4 ports (or non-zero Inspector faders) override start_channel + 0..3.
                    let chPorts = ["ch1", "ch2", "ch3", "ch4"]
                    for (offset, portName) in chPorts.enumerated() where startCh + offset < ArtNet.universeSize {
                        let isWired = graph.wires.contains(where: { $0.to == id && $0.toPort == portName })
                        if isWired {
                            let v = wiredScalar(portName, default: 0)
                            frame[startCh + offset] = toDMXByte(v)
                            if offset == 0 { primaryOut = v }
                        } else {
                            let slider = floatParam(portName, 0)
                            if slider > 1e-6 {
                                frame[startCh + offset] = toDMXByte(slider)
                                if offset == 0 && primaryOut == 0 { primaryOut = slider }
                            }
                        }
                    }
                }
                dmx.channels = frame

                if enabled && !host.isEmpty {
                    let minInterval = 1.0 / rateHz
                    if time - dmx.lastSendTime >= minInterval - 1e-4 || dmx.lastSendTime < 0 {
                        dmx.sender.send(
                            channels: frame,
                            universe: universe,
                            subnet: subnet,
                            net: net,
                            host: host,
                            port: port
                        )
                        dmx.lastSendTime = time
                    }
                    if blackout {
                        dataPreviews[id] = "BLACKOUT (U\(net).\(subnet).\(universe))"
                    } else {
                        let c0 = frame[startCh]
                        let c1 = startCh + 1 < ArtNet.universeSize ? frame[startCh + 1] : 0
                        let c2 = startCh + 2 < ArtNet.universeSize ? frame[startCh + 2] : 0
                        let c3 = startCh + 3 < ArtNet.universeSize ? frame[startCh + 3] : 0
                        dataPreviews[id] = "U\(net).\(subnet).\(universe) @\(startCh + 1) [\(c0),\(c1),\(c2),\(c3)]"
                    }
                } else {
                    dataPreviews[id] = "OFF (\(host):\(portInt))"
                }
                dmxOuts[id] = dmx
                clamped = blackout ? 0 : primaryOut

            case "smooth":
                let x = wiredScalar("in", fallbackParam: "in", default: 0)
                let tau = max(0, floatParam("smooth", 0.2))
                if tau <= 1e-4 || dt <= 0 {
                    smoothed[id] = x
                    clamped = min(max(x, 0), 1)
                } else {
                    let prev = smoothed[id] ?? x
                    let alpha = 1 - exp(-dt / tau)
                    let next = prev + (x - prev) * alpha
                    smoothed[id] = next
                    clamped = min(max(next, 0), 1)
                }

            case "trigger":
                let x = wiredScalar("in", fallbackParam: "in", default: 0)
                let prev = lastTriggerIn[id] ?? x
                lastTriggerIn[id] = x
                let thresh = floatParam("threshold", 0.5)
                let hyst = floatParam("hysteresis", 0.05)
                let edge = strParam("edge", "rising")
                let rising = prev < thresh - hyst && x >= thresh
                let falling = prev > thresh + hyst && x <= thresh
                let fired = (edge == "rising" && rising) || (edge == "falling" && falling) || (edge == "both" && (rising || falling))
                if fired { triggerPulseUntil[id] = time + max(0.02, floatParam("pulse", 0.12)) }
                clamped = (triggerPulseUntil[id] ?? -1) >= time ? 1 : 0

            case "clock":
                let mult = max(0.1, floatParam("mult", 1))
                let mode = strParam("mode", "beat")
                let beatVal = Signals.clock("beat", bpm: bpm * mult, time: time) ?? 0
                let barVal = Signals.clock("bar", bpm: bpm * mult, time: time) ?? 0
                let pulseVal = beatVal < 0.15 ? 1.0 : 0.0
                if mode == "pulse" {
                    clamped = pulseVal
                } else if mode == "bar" {
                    clamped = barVal
                } else {
                    clamped = beatVal
                }
                portOutputs[id] = ["out": clamped, "beat": beatVal, "bar": barVal, "pulse": pulseVal]

            case "time":
                let mode = strParam("mode", "seconds")
                let speed = floatParam("speed", 1)
                let offset = floatParam("offset", 0)
                let isPaused = rec.params["paused"] == .bool(true)
                let beatsTotal = (time * bpm / 60.0) * speed + offset
                let beatPhaseVal = beatsTotal - floor(beatsTotal)
                let barTotal = (time * bpm / 60.0 / 4.0) * speed + offset
                let barPhaseVal = barTotal - floor(barTotal)
                if isPaused, let held = heldTimeValues[id] {
                    clamped = held
                } else {
                    let base: Double
                    let suffix: String
                    switch mode {
                    case "beats":
                        base = time * bpm / 60.0
                        suffix = " b"
                    case "frames":
                        base = Double(frameIndex)
                        suffix = " f"
                    case "beat_phase":
                        clamped = beatPhaseVal
                        dataPreviews[id] = String(format: "%.2f", clamped)
                        outputs[id] = clamped
                        portOutputs[id] = ["out": clamped, "beats": beatsTotal, "beat_phase": beatPhaseVal, "bar_phase": barPhaseVal]
                        continue
                    case "bar_phase":
                        clamped = barPhaseVal
                        dataPreviews[id] = String(format: "%.2f", clamped)
                        outputs[id] = clamped
                        portOutputs[id] = ["out": clamped, "beats": beatsTotal, "beat_phase": beatPhaseVal, "bar_phase": barPhaseVal]
                        continue
                    default:
                        base = time
                        suffix = " s"
                    }
                    let val = base * speed + offset
                    heldTimeValues[id] = val
                    clamped = val
                    dataPreviews[id] = mode == "frames" ? "\(Int(clampingRounded: val))\(suffix)" : String(format: "%.2f%@", val, suffix)
                }
                portOutputs[id] = ["out": clamped, "beats": beatsTotal, "beat_phase": beatPhaseVal, "bar_phase": barPhaseVal]

            case "value":
                let vType = strParam("type", "Float").lowercased()
                switch vType {
                case "int":
                    let v = floatParam("value", 0).rounded()
                    clamped = v
                    dataPreviews[id] = "\(Int(clampingRounded: v))"
                case "bool":
                    let on: Bool = {
                        if case .bool(let b)? = rec.params["value"] { return b }
                        return floatParam("value", 0) >= 0.5
                    }()
                    clamped = on ? 1.0 : 0.0
                    dataPreviews[id] = on ? "true" : "false"
                case "vec2":
                    let vx = floatParam("value_x", 0)
                    let vy = floatParam("value_y", 0)
                    spreads[id] = SignalSpread([vx, vy])
                    clamped = vx
                    dataPreviews[id] = String(format: "(%.2f, %.2f)", vx, vy)
                case "vec3":
                    let vx = floatParam("value_x", 0)
                    let vy = floatParam("value_y", 0)
                    let vz = floatParam("value_z", 0)
                    spreads[id] = SignalSpread([vx, vy, vz])
                    clamped = vx
                    dataPreviews[id] = String(format: "(%.2f, %.2f, %.2f)", vx, vy, vz)
                case "color":
                    let hex = strParam("value", "#FFFFFFFF")
                    let c = RGBColor(hex: hex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)
                    spreads[id] = SignalSpread([c.r, c.g, c.b, c.a])
                    clamped = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
                    dataPreviews[id] = c.hexRGBA
                case "string":
                    let s = strParam("value", "")
                    clamped = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                    dataPreviews[id] = s.isEmpty ? "\"\"" : s
                default: // Float
                    let v = floatParam("value", 0.5)
                    clamped = v
                    dataPreviews[id] = String(format: "%.3f", v)
                }

            case "random":
                let rType = strParam("type", "Float").lowercased()
                let mode = strParam("mode", "Clock").lowercased()
                let rate = max(0.0625, floatParam("rate", 1.0))
                let lo = floatParam("min", 0.0)
                let hi = floatParam("max", 1.0)
                let minVal = min(lo, hi)
                let maxVal = max(lo, hi)
                let seed = UInt64(max(0, min(999999, Int(floatParam("seed", 42).rounded()))))
                let isGaussian = strParam("distribution", "Uniform").lowercased() == "gaussian"
                let smooth = min(max(floatParam("smooth", 0.0), 0.0), 1.0)
                let quantize = min(max(floatParam("quantize", 0.0), 0.0), 100.0)

                let hasTriggerWire = graph.wires.contains(where: { $0.to == id && $0.toPort == "trigger" })
                let stepIdx: Int64
                if mode == "static" {
                    stepIdx = 0
                } else if mode == "trigger" || hasTriggerWire {
                    let trigVal = wiredScalar("trigger", default: 0)
                    let prevTrig = randomLastTrigger[id] ?? 0
                    randomLastTrigger[id] = trigVal
                    var curStep = randomTriggerStep[id] ?? 0
                    if prevTrig < 0.5 && trigVal >= 0.5 {
                        curStep &+= 1
                        randomTriggerStep[id] = curStep
                    }
                    stepIdx = curStep
                } else {
                    let beats = time * bpm / 60.0
                    stepIdx = Int64(Int(clampingRounded: floor(beats / max(0.001, rate))))
                }

                let channels: Int = switch rType {
                case "vec2": 2
                case "vec3": 3
                case "color": 4
                default: 1
                }

                var targets: [Double] = []
                targets.reserveCapacity(channels)
                for ch in 0..<channels {
                    let u: Double
                    if isGaussian {
                        let u1 = max(1e-7, Self.deterministicUnit(seed: seed, step: stepIdx, channel: UInt64(ch * 2)))
                        let u2 = Self.deterministicUnit(seed: seed, step: stepIdx, channel: UInt64(ch * 2 + 1))
                        let z = sqrt(-2.0 * log(u1)) * cos(2.0 * .pi * u2)
                        u = min(max(0.5 + z / 6.0, 0.0), 1.0)
                    } else {
                        u = Self.deterministicUnit(seed: seed, step: stepIdx, channel: UInt64(ch))
                    }
                    var val: Double
                    if rType == "color" {
                        val = ch == 3 ? 1.0 : u
                    } else if rType == "bool" {
                        val = u >= 0.5 ? 1.0 : 0.0
                    } else if rType == "int" {
                        let span = floor(maxVal) - ceil(minVal)
                        if span >= 0 {
                            val = ceil(minVal) + floor(u * (span + 1.0))
                            val = min(val, floor(maxVal))
                        } else {
                            val = minVal.rounded()
                        }
                    } else {
                        val = minVal + u * (maxVal - minVal)
                    }
                    if quantize > 1e-6 && rType != "bool" && rType != "color" {
                        val = (val / quantize).rounded() * quantize
                    }
                    targets.append(val)
                }

                var currentVals = targets
                if smooth > 1e-4 && dt > 0 {
                    let prev = (randomSmoothed[id]?.count == channels) ? randomSmoothed[id]! : targets
                    let tau = pow(smooth, 1.5) * 1.2
                    let alpha = 1.0 - exp(-dt / max(tau, 1e-4))
                    currentVals = zip(prev, targets).map { p, t in
                        var next = p + (t - p) * alpha
                        if quantize > 1e-6 && rType != "bool" && rType != "color" {
                            next = (next / quantize).rounded() * quantize
                        }
                        return next
                    }
                }
                randomSmoothed[id] = currentVals

                switch rType {
                case "int":
                    let v = currentVals[0].rounded()
                    clamped = v
                    dataPreviews[id] = "\(Int(clampingRounded: v))"
                case "bool":
                    let on = currentVals[0] >= 0.5
                    clamped = on ? 1.0 : 0.0
                    dataPreviews[id] = on ? "true" : "false"
                case "vec2":
                    spreads[id] = SignalSpread(currentVals)
                    clamped = currentVals[0]
                    dataPreviews[id] = String(format: "(%.2f, %.2f)", currentVals[0], currentVals[1])
                case "vec3":
                    spreads[id] = SignalSpread(currentVals)
                    clamped = currentVals[0]
                    dataPreviews[id] = String(format: "(%.2f, %.2f, %.2f)", currentVals[0], currentVals[1], currentVals[2])
                case "color":
                    let c = RGBColor(r: currentVals[0], g: currentVals[1], b: currentVals[2], a: 1.0)
                    spreads[id] = SignalSpread([c.r, c.g, c.b, c.a])
                    clamped = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
                    dataPreviews[id] = c.hexRGBA
                default: // Float
                    clamped = currentVals[0]
                    dataPreviews[id] = String(format: "%.3f", currentVals[0])
                }

            case "spread":
                let mode = strParam("mode", "lfo")
                let count = max(1, min(32, Int(floatParam("count", 8))))
                let from = floatParam("from", 0)
                let to = floatParam("to", 1)
                let index = Int(floatParam("index", 0))
                let recycle = SignalSpread.RecycleMode(rawValue: strParam("recycle", "wrap")) ?? .wrap
                let rate = max(0.01, floatParam("rate", 0.5))
                let aSpread = graph.wires.first(where: { $0.to == id && $0.toPort == "a" }).flatMap { spreads[$0.from] }
                    ?? SignalSpread([wiredScalar("a", fallbackParam: "from", default: from)])
                let bSpread = graph.wires.first(where: { $0.to == id && $0.toPort == "b" }).flatMap { spreads[$0.from] }
                    ?? SignalSpread([wiredScalar("b", fallbackParam: "to", default: to)])
                let result: SignalSpread
                switch mode {
                case "linear": result = SignalSpread.linear(from: from, to: to, count: count)
                case "lfo": result = SignalSpread.lfoSpread(shape: "sine", hz: rate, time: time, count: count)
                case "cons": result = SignalSpread.cons(from, aSpread)
                case "concat": result = SignalSpread.concat(aSpread, bSpread)
                case "get_slice":
                    result = SignalSpread([aSpread.slice(at: index, mode: recycle)])
                default: result = SignalSpread.linear(from: from, to: to, count: count)
                }
                spreads[id] = result
                dataPreviews[id] = "[\(result.values.prefix(6).map { String(format: "%.2f", $0) }.joined(separator: ", "))\(result.count > 6 ? "…" : "")] (\(result.count))"
                clamped = min(max(result.slice(at: index, mode: recycle), 0), 1)

            case "data-table":
                let raw = strParam("raw", "")
                let wiredRow: Double? = graph.wires.first(where: { $0.to == id && $0.toPort == "row" }).flatMap { outputs[$0.from] }
                let row = max(0, Int(floatParam("row", 0)))
                let col = max(0, Int(floatParam("col", 0)))
                let parsed = Self.parseTableCell(raw: raw, row: row, col: col, rowFraction: wiredRow)
                dataPreviews[id] = parsed.preview
                clamped = min(max(parsed.value, 0), 1)

            case "http":
                let url = strParam("url", "")
                let path = strParam("json_path", "")
                let interval = max(1, floatParam("interval", 5))
                clamped = evaluateHTTP(id: id, url: url, path: path, interval: interval, time: time)

            case "pd":
                let src = pdSources[id] ?? strParam("source", "")
                let inlet = wiredScalar("in", fallbackParam: "inlet", default: 0)
                if src.isEmpty {
                    clamped = inlet
                } else {
                    let model: PdPatchModel
                    if let cached = pdCache[id], cached.source == src {
                        model = cached.model
                    } else {
                        model = PdPatchModel.parse(src)
                        pdCache[id] = (src, model)
                    }
                    clamped = min(max(model.evaluate(time: time, inlet: inlet), 0), 1)
                }

            default:
                clamped = 0
            }
            outputs[id] = clamped
        }
        return outputs
    }

    private static func deterministicUnit(seed: UInt64, step: Int64, channel: UInt64) -> Double {
        var z = seed &* 0x9E3779B97F4A7C15
        z ^= UInt64(bitPattern: step) &* 0xBF58476D1CE4E5B9
        z ^= (channel &+ 1) &* 0x94D049BB133111EB
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        // Top 53 bits -> uniform [0, 1)
        return Double(z >> 11) / Double(UInt64(1) << 53)
    }

    private static func parseTableCell(raw: String, row: Int, col: Int, rowFraction: Double? = nil) -> (value: Double, preview: String) {
        func effectiveRow(count: Int) -> Int {
            guard count > 0 else { return 0 }
            if let f = rowFraction {
                return min(count - 1, max(0, Int(floor(min(max(f, 0), 0.999999) * Double(count)))))
            }
            return row % count
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            if let arr = json as? [[String: Any]], !arr.isEmpty {
                let item = arr[effectiveRow(count: arr.count)]
                let keys = item.keys.sorted()
                guard !keys.isEmpty else { return (0, "empty") }
                let key = keys[col % keys.count]
                let val = (item[key] as? NSNumber)?.doubleValue ?? Double("\(item[key] ?? 0)") ?? 0
                return (val, "\(key): \(item[key] ?? "")")
            }
            if let dict = json as? [String: Any], !dict.isEmpty {
                let keys = dict.keys.sorted()
                let key = keys[effectiveRow(count: keys.count)]
                let val = (dict[key] as? NSNumber)?.doubleValue ?? Double("\(dict[key] ?? 0)") ?? 0
                return (val, "\(key): \(dict[key] ?? "")")
            }
        }
        let lines = trimmed.split(whereSeparator: \.isNewline).map { String($0) }
        guard !lines.isEmpty else { return (0, "empty") }
        let idx = rowFraction != nil ? effectiveRow(count: lines.count) : min(row, lines.count - 1)
        let line = lines[idx]
        let cells = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cells.isEmpty else { return (0, "") }
        let cell = cells[min(col, cells.count - 1)]
        return (Double(cell) ?? 0, "\(cell) (r\(idx)c\(min(col, cells.count - 1)))")
    }

    private func evaluateHTTP(id: NodeID, url: String, path: String, interval: Double, time: Double) -> Double {
        guard !url.isEmpty, let parsedURL = URL(string: url),
              parsedURL.scheme == "http" || parsedURL.scheme == "https" else {
            dataPreviews[id] = url.isEmpty ? "no URL" : "invalid URL"
            return 0
        }
        let nowWall = ProcessInfo.processInfo.systemUptime
        let state = lock.withLock { () -> (cached: (url: String, timestamp: Double, value: Double, preview: String)?, shouldFetch: Bool) in
            let cached = httpFetched[id]
            let stale = cached == nil || cached!.url != url || (nowWall - cached!.timestamp >= interval)
            if stale && !httpInFlight.contains(id) {
                httpInFlight.insert(id)
                return (cached, true)
            }
            return (cached, false)
        }
        if let cached = state.cached { dataPreviews[id] = cached.preview }
        if state.shouldFetch {
            URLSession.shared.dataTask(with: parsedURL) { [weak self] data, _, error in
                guard let self else { return }
                let (val, preview): (Double, String) = {
                    if let error { return (0, "err: \(error.localizedDescription)") }
                    guard let data else { return (0, "empty") }
                    if let obj = try? JSONSerialization.jsonObject(with: data) {
                        let extracted = Self.extractJSONPath(obj, path: path)
                        return (extracted.value, extracted.preview)
                    }
                    let txt = String(decoding: data.prefix(64), as: UTF8.self)
                    return (Double(txt.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0, txt)
                }()
                let doneWall = ProcessInfo.processInfo.systemUptime
                self.lock.withLock {
                    self.httpFetched[id] = (url, doneWall, val, preview)
                    self.httpInFlight.remove(id)
                }
            }.resume()
        }
        return state.cached?.value ?? 0
    }

    public static func extractJSONPath(_ json: Any, path: String) -> (value: Double, preview: String) {
        var cur: Any = json
        for key in path.split(separator: ".").map(String.init) where !key.isEmpty {
            if let dict = cur as? [String: Any], let next = dict[key] { cur = next }
            else if let arr = cur as? [Any], let idx = Int(key), arr.indices.contains(idx) { cur = arr[idx] }
            else { return (0, "missing: \(key)") }
        }
        if let num = cur as? NSNumber { return (num.doubleValue, String(format: "%.3f", num.doubleValue)) }
        if let s = cur as? String { return (Double(s) ?? 0, s) }
        return (0, "\(cur)")
    }
}

/// Rolling signal history buffer for inline sparklines in Inspector and Patchbay scopes.
public struct SignalHistory: Sendable {
    public var capacity: Int
    private var samples: [String: [Double]] = [:]

    public init(capacity: Int = 48) {
        self.capacity = max(8, capacity)
    }

    public mutating func record(_ value: Double, for key: String) {
        var list = samples[key] ?? []
        list.append(min(max(value, 0), 1))
        if list.count > capacity { list.removeFirst(list.count - capacity) }
        samples[key] = list
    }

    public func trace(for key: String) -> [Double] {
        samples[key] ?? []
    }

    public mutating func clear() {
        samples.removeAll()
    }
}
