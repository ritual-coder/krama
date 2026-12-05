import CoreMIDI
import Foundation
import Testing
@testable import KramaCore

@Test func clockAndLFOsGiveValuesFromTime() {
    #expect(Signals.lfo("saw", hz: 1, time: 2.25) == 0.25)
    #expect(Signals.lfo("square", hz: 2, time: 0.1) == 1 && Signals.lfo("square", hz: 2, time: 0.3) == 0)
    #expect(abs(Signals.lfo("sine", hz: 1, time: 0.5)! - 1) < 1e-9 && abs(Signals.lfo("sine", hz: 1, time: 0)!) < 1e-9)
    #expect(Signals.lfo("triangle", hz: 1, time: 0.75) == 0.5)
    let r1 = Signals.lfo("random", hz: 1, time: 3.1)!, r2 = Signals.lfo("random", hz: 1, time: 3.9)!, r3 = Signals.lfo("random", hz: 1, time: 4.1)!
    #expect(r1 == r2 && r1 != r3 && (0...1).contains(r1))  // held through a cycle, new the next
    #expect(Signals.lfo("wobble", hz: 1, time: 0) == nil)
    #expect(Signals.clock("beat", bpm: 120, time: 0.75) == 0.5)       // 2 beats a second
    #expect(Signals.clock("bar", bpm: 120, time: 1) == 0.5)           // 4 beats a bar
    #expect(Signals.value(at: "/lfo/saw/0.5", time: 1, bpm: 120) == 0.5)
    #expect(Signals.value(at: "/time/clock/beat", time: 0.25, bpm: 120) == 0.5)
}

@Test func midiMessagesAndShorthand() throws {
    #expect(Signals.midi(status: 0xB1, 74, 127)! == ("ch2/cc74", 1))
    #expect(Signals.midi(status: 0x90, 60, 0)! == ("ch1/note60", 0))
    #expect(Signals.midi(status: 0x80, 60, 64)! == ("ch1/note60", 0))
    #expect(Signals.midi(status: 0xE0, 0x7F, 0x7F)! == ("ch1/pitch", 1))
    #expect(Signals.midi(status: 0xF8, 0, 0) == nil)  // clock tick: not a control
    #expect(Signals.midiName("APC40 mkII / Port 1") == "apc40-mkii-port-1")
    #expect(try Bus.address("midi.cc1", nodes: [], audio: nil, midi: "apc40") == "/midi/apc40/ch1/cc1")
    #expect(try Bus.address("midi.ch2.note60", nodes: [], audio: nil, midi: "apc40") == "/midi/apc40/ch2/note60")
    #expect(try Bus.address("lfo.sine", nodes: [], audio: nil) == "/lfo/sine/1")
    #expect(try Bus.address("lfo.saw.0.25", nodes: [], audio: nil) == "/lfo/saw/0.25")
    #expect(try Bus.address("clock.bar", nodes: [], audio: nil) == "/time/clock/bar")
    #expect(throws: ConfigError.self) { try Bus.address("midi.cc1", nodes: [], audio: nil) }        // no device
    #expect(throws: ConfigError.self) { try Bus.address("midi.cc200", nodes: [], audio: nil, midi: "x") }
    #expect(throws: ConfigError.self) { try Bus.address("lfo.wobble", nodes: [], audio: nil) }
    #expect(throws: ConfigError.self) { try Bus.address("lfo.sine.0", nodes: [], audio: nil) }
}

/// A real CoreMIDI round trip: a virtual knob the test creates sends a control change.
@Test func midiInputHearsAVirtualDevice() async throws {
    let input = try MIDIInput()
    var client = MIDIClientRef(), source = MIDIEndpointRef()
    #expect(MIDIClientCreateWithBlock("krama test" as CFString, &client) { _ in } == noErr)
    defer { MIDIEndpointDispose(source); MIDIClientDispose(client) }
    #expect(MIDISourceCreateWithProtocol(client, "Krama Test Knob" as CFString, ._1_0, &source) == noErr)
    input.connectAll()
    #expect(input.devices.contains("krama-test-knob"), "\(input.devices)")

    var list = MIDIEventList()
    let packet = MIDIEventListInit(&list, ._1_0)
    var word: UInt32 = 0x2000_0000 | 0xB2 << 16 | 7 << 8 | 127  // channel 3, CC 7, full
    _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, 1, &word)
    #expect(MIDIReceivedEventList(source, &list) == noErr)
    for _ in 0..<50 where input.value("/midi/krama-test-knob/ch3/cc7") == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(input.value("/midi/krama-test-knob/ch3/cc7") == 1)
    #expect(input.moved.first == "/midi/krama-test-knob/ch3/cc7")
}

@Test func mapSignalNodeRemapsClampsAndAppliesCurves() throws {
    // Unclamped linear remap extrapolates past input bounds (Fabric NumberRemapNode behavior)
    #expect(abs(SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 10, outMax: 20) - 15.0) < 1e-9)
    #expect(abs(SignalRemap.remap(1.5, inMin: 0, inMax: 1, outMin: 10, outMax: 20, clamp: false) - 25.0) < 1e-9)

    // Clamped remap respects normal AND inverted input/output ranges
    #expect(abs(SignalRemap.remap(1.5, inMin: 0, inMax: 1, outMin: 10, outMax: 20, clamp: true) - 20.0) < 1e-9)
    #expect(abs(SignalRemap.remap(-0.5, inMin: 0, inMax: 1, outMin: 10, outMax: 20, clamp: true) - 10.0) < 1e-9)
    #expect(abs(SignalRemap.remap(2.0, inMin: 1, inMax: 0, outMin: 0, outMax: 100, clamp: true) - 0.0) < 1e-9)
    #expect(abs(SignalRemap.remap(-1.0, inMin: 1, inMax: 0, outMin: 0, outMax: 100, clamp: true) - 100.0) < 1e-9)

    // Non-linear curves stay monotonic on [0, 1] and finite when extrapolating
    let easeInMid = SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: true, curve: .easeIn)
    let easeOutMid = SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: true, curve: .easeOut)
    let powerMid = SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: true, curve: .power, exponent: 3.0)
    let expMid = SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: true, curve: .exp, exponent: 2.0)
    let logMid = SignalRemap.remap(0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: true, curve: .log, exponent: 2.0)
    #expect(abs(easeInMid - 0.25) < 1e-9)
    #expect(abs(easeOutMid - 0.75) < 1e-9)
    #expect(abs(powerMid - 0.125) < 1e-9)
    #expect(expMid < 0.25 && expMid > 0)
    #expect(logMid > 0.75 && logMid < 1)
    for curve in SignalRemap.Curve.allCases {
        let neg = SignalRemap.remap(-0.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: false, curve: curve, exponent: 2.5)
        let pos = SignalRemap.remap(1.5, inMin: 0, inMax: 1, outMin: 0, outMax: 1, clamp: false, curve: curve, exponent: 2.5)
        #expect(neg.isFinite && pos.isFinite)
    }

    // End-to-end SignalNodeEngine graph evaluation: value -> map
    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let mapPorts = SignalNodeEngine.defaultPorts(for: "map")
    let valID = try graph.add(NodeRecord(
        name: "src", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0.5), "min": .float(0), "max": .float(1)]
    ))
    let mapID = try graph.add(NodeRecord(
        name: "m1", kind: "map", inputs: mapPorts.inputs, outputs: mapPorts.outputs,
        params: [
            "in_min": .float(0), "in_max": .float(1),
            "out_min": .float(0.2), "out_max": .float(0.8),
            "clamp": .bool(true), "curve": .string("ease_in"), "exponent": .float(2.0),
        ]
    ))
    try graph.connect(valID, "out", to: mapID, "in")

    let engine = SignalNodeEngine()
    let out = engine.evaluate(graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120)
    // 0.5 -> ease_in 0.25 -> 0.2 + 0.25 * 0.6 = 0.35
    #expect(abs((out[mapID] ?? -1) - 0.35) < 1e-9)
    #expect(engine.dataPreviews[mapID] == "0.350")
}

@Test func counterSignalNodeCountsWrapsPingPongsAndResets() throws {
    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let cntPorts = SignalNodeEngine.defaultPorts(for: "counter")
    let trigID = try graph.add(NodeRecord(
        name: "trig", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0)]
    ))
    let resetID = try graph.add(NodeRecord(
        name: "rst", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0)]
    ))
    let cntID = try graph.add(NodeRecord(
        name: "c1", kind: "counter", inputs: cntPorts.inputs, outputs: cntPorts.outputs,
        params: ["min": .float(0), "max": .float(3), "step": .float(1), "mode": .string("wrap"), "threshold": .float(0.5)]
    ))
    try graph.connect(trigID, "out", to: cntID, "trigger")
    try graph.connect(resetID, "out", to: cntID, "reset")

    let engine = SignalNodeEngine()
    func tick(trig: Double, reset: Double = 0, mode: String? = nil) -> Double {
        var ov: [NodeID: [String: ParamValue]] = [
            trigID: ["value": .float(trig)],
            resetID: ["value": .float(reset)],
        ]
        if let mode { ov[cntID] = ["mode": .string(mode)] }
        let out = engine.evaluate(graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120, paramOverrides: ov)
        return out[cntID] ?? -999
    }

    // Initial state at min = 0
    #expect(tick(trig: 0) == 0)
    // Rising edges advance 1, 2, 3, then wrap to 0; sustained high does not double-count
    #expect(tick(trig: 1) == 1)
    #expect(tick(trig: 1) == 1)
    #expect(tick(trig: 0) == 1)
    #expect(tick(trig: 1) == 2)
    #expect(tick(trig: 0) == 2)
    #expect(tick(trig: 1) == 3)
    #expect(abs((engine.outputValue(for: cntID, port: "norm") ?? -1) - 1.0) < 1e-9)
    #expect(tick(trig: 0) == 3)
    #expect(tick(trig: 1) == 0) // wrapped!
    #expect(tick(trig: 0) == 0)

    // Ping-pong mode: 0 -> 1 -> 2 -> 3 -> 2 -> 1
    #expect(tick(trig: 1, mode: "ping_pong") == 1)
    #expect(tick(trig: 0, mode: "ping_pong") == 1)
    #expect(tick(trig: 1, mode: "ping_pong") == 2)
    #expect(tick(trig: 0, mode: "ping_pong") == 2)
    #expect(tick(trig: 1, mode: "ping_pong") == 3)
    #expect(tick(trig: 0, mode: "ping_pong") == 3)
    #expect(tick(trig: 1, mode: "ping_pong") == 2)
    #expect(tick(trig: 0, mode: "ping_pong") == 2)

    // Reset rising edge returns to min = 0
    #expect(tick(trig: 0, reset: 1, mode: "ping_pong") == 0)
    #expect(engine.dataPreviews[cntID] == "0")
}

@Test func compareAndGateSignalNodesCompareRouteFreezeAndPass() throws {
    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let cmpPorts = SignalNodeEngine.defaultPorts(for: "compare")
    let gatePorts = SignalNodeEngine.defaultPorts(for: "gate")

    let sigID = try graph.add(NodeRecord(
        name: "sig", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0.8)]
    ))
    let cmpID = try graph.add(NodeRecord(
        name: "cmp1", kind: "compare", inputs: cmpPorts.inputs, outputs: cmpPorts.outputs,
        params: ["op": .string(">"), "b": .float(0.5), "epsilon": .float(0.01)]
    ))
    let gateID = try graph.add(NodeRecord(
        name: "gate1", kind: "gate", inputs: gatePorts.inputs, outputs: gatePorts.outputs,
        params: ["mode": .string("route"), "unselected": .string("freeze"), "wrap": .bool(true)]
    ))
    try graph.connect(sigID, "out", to: cmpID, "a")
    try graph.connect(sigID, "out", to: gateID, "in")
    try graph.connect(cmpID, "out", to: gateID, "index")

    let engine = SignalNodeEngine()

    // 0.8 > 0.5 -> cmp1 = 1 -> routes sig (0.8) to out1
    _ = engine.evaluate(graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120)
    #expect(engine.outputValue(for: cmpID, port: "out") == 1.0)
    #expect(engine.outputValue(for: cmpID, port: "inv") == 0.0)
    #expect(abs((engine.outputValue(for: gateID, port: "out1") ?? -1) - 0.8) < 1e-9)
    #expect(abs((engine.outputValue(for: gateID, port: "out0") ?? -1) - 0.0) < 1e-9)

    // Drop sig to 0.2 -> cmp1 = 0 -> routes 0.2 to out0 while out1 stays FROZEN at 0.8!
    _ = engine.evaluate(graph: graph.snapshot, time: 0.02, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [sigID: ["value": .float(0.2)]])
    #expect(engine.outputValue(for: cmpID, port: "out") == 0.0)
    #expect(engine.outputValue(for: cmpID, port: "inv") == 1.0)
    #expect(abs((engine.outputValue(for: gateID, port: "out0") ?? -1) - 0.2) < 1e-9)
    #expect(abs((engine.outputValue(for: gateID, port: "out1") ?? -1) - 0.8) < 1e-9)

    // Pass mode + zero unselected: closed gate drops `out` to 0, open gate passes `in`
    _ = engine.evaluate(graph: graph.snapshot, time: 0.04, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [
                            sigID: ["value": .float(0.2)],
                            gateID: ["mode": .string("pass"), "unselected": .string("zero")],
                        ])
    #expect(abs((engine.outputValue(for: gateID, port: "out") ?? -1) - 0.0) < 1e-9)

    _ = engine.evaluate(graph: graph.snapshot, time: 0.06, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [
                            sigID: ["value": .float(0.9)],
                            gateID: ["mode": .string("pass"), "unselected": .string("zero")],
                        ])
    #expect(abs((engine.outputValue(for: gateID, port: "out") ?? -1) - 0.9) < 1e-9)

    // Equality with epsilon tolerance
    _ = engine.evaluate(graph: graph.snapshot, time: 0.08, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [
                            sigID: ["value": .float(0.505)],
                            cmpID: ["op": .string("=="), "b": .float(0.5), "epsilon": .float(0.01)],
                        ])
    #expect(engine.outputValue(for: cmpID, port: "out") == 1.0)
}

@Test func sampleHoldAndDelaySignalNodesHoldAndRingBuffer() throws {
    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let shPorts = SignalNodeEngine.defaultPorts(for: "sample-hold")
    let dlyPorts = SignalNodeEngine.defaultPorts(for: "delay")

    let sigID = try graph.add(NodeRecord(
        name: "sig", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0)]
    ))
    let trigID = try graph.add(NodeRecord(
        name: "trig", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0)]
    ))
    let rstID = try graph.add(NodeRecord(
        name: "rst", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0)]
    ))
    let shID = try graph.add(NodeRecord(
        name: "sh1", kind: "sample-hold", inputs: shPorts.inputs, outputs: shPorts.outputs,
        params: ["mode": .string("edge"), "reset_value": .float(-1), "threshold": .float(0.5)]
    ))
    let dlyID = try graph.add(NodeRecord(
        name: "dly1", kind: "delay", inputs: dlyPorts.inputs, outputs: dlyPorts.outputs,
        params: ["frames": .float(3), "feedback": .float(0), "mix": .float(1)]
    ))
    try graph.connect(sigID, "out", to: shID, "in")
    try graph.connect(trigID, "out", to: shID, "sample")
    try graph.connect(rstID, "out", to: shID, "reset")
    try graph.connect(sigID, "out", to: dlyID, "in")

    let engine = SignalNodeEngine()
    func step(sig: Double, trig: Double, rst: Double = 0, shMode: String = "edge", dlyFeedback: Double = 0) -> (sh: Double, dly: Double) {
        let out = engine.evaluate(
            graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120,
            paramOverrides: [
                sigID: ["value": .float(sig)],
                trigID: ["value": .float(trig)],
                rstID: ["value": .float(rst)],
                shID: ["mode": .string(shMode)],
                dlyID: ["feedback": .float(dlyFeedback)],
            ]
        )
        return (out[shID] ?? -999, out[dlyID] ?? -999)
    }

    // Frame 0: sig = 0.25, trig = 1 -> S&H captures 0.25; delay (3f) still warming up -> 0
    let r0 = step(sig: 0.25, trig: 1)
    #expect(abs(r0.sh - 0.25) < 1e-9)
    #expect(abs(r0.dly - 0.0) < 1e-9)

    // Frame 1: sig = 0.75, trig stays 1 -> S&H holds 0.25 (edge mode); delay -> 0
    let r1 = step(sig: 0.75, trig: 1)
    #expect(abs(r1.sh - 0.25) < 1e-9)
    #expect(abs(r1.dly - 0.0) < 1e-9)

    // Frame 2: sig = 0.90, trig drops 0 -> S&H still holds 0.25; delay -> 0
    let r2 = step(sig: 0.90, trig: 0)
    #expect(abs(r2.sh - 0.25) < 1e-9)
    #expect(abs(r2.dly - 0.0) < 1e-9)

    // Frame 3: sig = 0.40, trig rises 1 -> S&H captures 0.40; delay outputs Frame 0's 0.25!
    let r3 = step(sig: 0.40, trig: 1)
    #expect(abs(r3.sh - 0.40) < 1e-9)
    #expect(abs(r3.dly - 0.25) < 1e-9)

    // Frame 4: sig = 0.10, rst rises 1 -> S&H resets to -1; delay outputs Frame 1's 0.75!
    let r4 = step(sig: 0.10, trig: 0, rst: 1)
    #expect(abs(r4.sh - (-1.0)) < 1e-9)
    #expect(abs(r4.dly - 0.75) < 1e-9)

    // Frame 5: level mode tracks while trig high, delay outputs Frame 2's 0.90!
    let r5 = step(sig: 0.66, trig: 1, rst: 0, shMode: "level")
    #expect(abs(r5.sh - 0.66) < 1e-9)
    #expect(abs(r5.dly - 0.90) < 1e-9)

    // Frame 6: level mode holds when trig drops low, delay outputs Frame 3's 0.40!
    let r6 = step(sig: 0.12, trig: 0, rst: 0, shMode: "level")
    #expect(abs(r6.sh - 0.66) < 1e-9)
    #expect(abs(r6.dly - 0.40) < 1e-9)
}

@Test func midiOutSignalNodeSendsCCAndNoteThroughCoreMIDI() async throws {
    let input = try MIDIInput()
    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let midiPorts = SignalNodeEngine.defaultPorts(for: "midi-out")

    let valID = try graph.add(NodeRecord(
        name: "v1", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(1.0)]
    ))
    let ccID = try graph.add(NodeRecord(
        name: "midi1", kind: "midi-out", inputs: midiPorts.inputs, outputs: midiPorts.outputs,
        params: [
            "destination": .string("Krama Out"),
            "mode": .string("cc"),
            "channel": .float(2),
            "cc": .float(74),
            "enabled": .bool(true),
        ]
    ))
    try graph.connect(valID, "out", to: ccID, "in")

    let engine = SignalNodeEngine()
    defer { engine.resetState(for: ccID) }
    // First evaluation initializes the virtual "Krama Out" source and sends CC74 = 127 on ch2
    _ = engine.evaluate(graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120)
    input.connectAll()
    // Re-send a fresh CC value now that MIDIInput has connected to "Krama Out"
    _ = engine.evaluate(graph: graph.snapshot, time: 0.02, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [valID: ["value": .float(0.5)]])

    for _ in 0..<50 where input.value("/midi/krama-out/ch2/cc74") == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    let receivedCC = input.value("/midi/krama-out/ch2/cc74") ?? -1
    #expect(abs(receivedCC - (64.0 / 127.0)) < 0.02)
    #expect(engine.dataPreviews[ccID] == "ch2 CC74=64")

    // Switch to Note mode: rising edge sends Note On, falling edge sends Note Off
    _ = engine.evaluate(graph: graph.snapshot, time: 0.04, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [
                            valID: ["value": .float(1.0)],
                            ccID: ["mode": .string("note"), "channel": .float(2), "note": .float(60), "velocity": .float(127)],
                        ])
    for _ in 0..<50 where input.value("/midi/krama-out/ch2/note60") == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect((input.value("/midi/krama-out/ch2/note60") ?? 0) > 0.9)

    _ = engine.evaluate(graph: graph.snapshot, time: 0.06, dt: 1.0 / 60.0, bpm: 120,
                        paramOverrides: [
                            valID: ["value": .float(0.0)],
                            ccID: ["mode": .string("note"), "channel": .float(2), "note": .float(60)],
                        ])
    for _ in 0..<50 where (input.value("/midi/krama-out/ch2/note60") ?? 1) != 0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(input.value("/midi/krama-out/ch2/note60") == 0)
}
