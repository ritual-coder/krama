import Foundation
import Testing
@testable import KramaCore

@Test func patchbayDragGraphMatchesPipeAndPatchStudioTOML() throws {
    // Path A: Built interactively by dragging / Patchbay mutations (added in reverse/arbitrary order).
    var dragGraph = Graph()
    var dragState = PatchbayState()
    var dragPatches = PatchTable()

    let mixID = try dragGraph.add(NodeRecord(
        name: "mix1", kind: "mix",
        inputs: [Port("layer1", .texture), Port("layer2", .texture)],
        outputs: [Port("out", .texture)],
        params: ["opacity": .float(0.8)]
    ))
    let fxID = try dragGraph.add(NodeRecord(
        name: "bloom.fs", kind: "shader",
        inputs: [Port("inputImage", .texture)],
        outputs: [Port("out", .texture)],
        params: ["intensity": .float(0.65)]
    ))
    let vidID = try dragGraph.add(NodeRecord(
        name: "clip.mov", kind: "video",
        inputs: [],
        outputs: [Port("out", .texture)]
    ))
    _ = try dragGraph.add(NodeRecord(
        name: "lfo1", kind: "lfo",
        inputs: [],
        outputs: [Port("out", .signal)],
        params: ["rate": .float(2.0), "shape": .string("sine")]
    ))

    try dragGraph.connect(vidID, "out", to: fxID, "inputImage")
    try dragGraph.connect(fxID, "out", to: mixID, "layer1")
    dragState.setPosition(Point2D(x: 120, y: 80), for: vidID, lens: .patchbay)
    dragState.bypassed.insert(mixID)
    dragPatches.add(Patch(source: "/sig/lfo1/out", target: "/node/bloom.fs/intensity", smooth: 0.1))

    let tomlFromDrag = StudioGraphSerializer.serialize(
        graph: dragGraph.snapshot,
        patches: dragPatches.patches,
        macros: ["master": 0.9],
        patchbay: dragState
    )

    // Path B: Built programmatically via `krm pipe` + `krm patch` semantics (ordered pipeline).
    let plan = try PipeParser.parse(
        "video:clip.mov |> isf:bloom.fs --intensity=0.65 --bind intensity=/sig/lfo1/out |> mix:mix1 --opacity=0.8"
    )
    #expect(plan.stages.count == 3)

    var cmdGraph = Graph()
    var cmdState = PatchbayState()
    var cmdPatches = PatchTable()

    let cVid = try cmdGraph.add(NodeRecord(name: "clip.mov", kind: "video", outputs: [Port("out", .texture)]))
    let cFx = try cmdGraph.add(NodeRecord(name: "bloom.fs", kind: "shader", inputs: [Port("inputImage", .texture)], outputs: [Port("out", .texture)], params: ["intensity": .float(0.65)]))
    let cMix = try cmdGraph.add(NodeRecord(name: "mix1", kind: "mix", inputs: [Port("layer1", .texture), Port("layer2", .texture)], outputs: [Port("out", .texture)], params: ["opacity": .float(0.8)]))
    _ = try cmdGraph.add(NodeRecord(name: "lfo1", kind: "lfo", outputs: [Port("out", .signal)], params: ["shape": .string("sine"), "rate": .float(2.0)]))

    try cmdGraph.connect(cVid, "out", to: cFx, "inputImage")
    try cmdGraph.connect(cFx, "out", to: cMix, "layer1")
    cmdState.bypassed.insert(cMix)
    cmdPatches.add(Patch(source: "/sig/lfo1/out", target: "/node/bloom.fs/intensity", smooth: 0.1))

    let tomlFromCommands = StudioGraphSerializer.serialize(
        graph: cmdGraph.snapshot,
        patches: cmdPatches.patches,
        macros: ["master": 0.9],
        patchbay: cmdState
    )

    #expect(tomlFromDrag == tomlFromCommands)
    #expect(tomlFromDrag.contains("schema_version = 1"))
    #expect(tomlFromDrag.contains("bypassed = true"))

    // Verify `krm studio export-script` output
    let script = StudioScriptExporter.exportScript(graph: cmdGraph.snapshot, patches: cmdPatches.patches, patchbay: cmdState)
    #expect(script.hasPrefix("#!/usr/bin/env bash"))
    #expect(script.contains("\"$KRM\" node add lfo lfo1"))
    #expect(script.contains("\"$KRM\" connect clip.mov bloom.fs inputImage"))
    #expect(script.contains("\"$KRM\" patch '/sig/lfo1/out -> /node/bloom.fs/intensity'"))
    #expect(script.contains("\"$KRM\" bypass mix1 on"))
}

@Test func signalNodesSpreadsMathAndPdPatchesEvaluateDeterministically() throws {
    var graph = Graph()
    let lfoID = try graph.add(NodeRecord(name: "lfo1", kind: "lfo", outputs: [Port("out", .signal)],
                                         params: ["shape": .string("saw"), "rate": .float(1.0), "amp": .float(1.0), "offset": .float(0.0)]))
    let mathID = try graph.add(NodeRecord(name: "math1", kind: "math", inputs: [Port("a", .signal), Port("b", .signal), Port("c", .signal)],
                                          outputs: [Port("out", .signal)],
                                          params: ["op": .string("expr"), "expr": .string("clamp(a * 0.5 + 0.25, 0, 1)")]))
    try graph.connect(lfoID, "out", to: mathID, "a")

    let smoothID = try graph.add(NodeRecord(name: "smooth1", kind: "smooth", inputs: [Port("in", .signal)], outputs: [Port("out", .signal)],
                                            params: ["smooth": .float(0.1)]))
    try graph.connect(mathID, "out", to: smoothID, "in")

    let triggerID = try graph.add(NodeRecord(name: "trig1", kind: "trigger", inputs: [Port("in", .signal)], outputs: [Port("out", .signal)],
                                             params: ["threshold": .float(0.5), "hysteresis": .float(0.02), "edge": .string("rising"), "pulse": .float(0.2)]))
    try graph.connect(lfoID, "out", to: triggerID, "in")

    let spreadID = try graph.add(NodeRecord(name: "spread1", kind: "spread", outputs: [Port("out", .signal), Port("data", .data)],
                                            params: ["mode": .string("linear"), "count": .float(5), "from": .float(0), "to": .float(1), "index": .float(7), "recycle": .string("wrap")]))

    let tableID = try graph.add(NodeRecord(name: "tbl1", kind: "data-table", outputs: [Port("data", .data), Port("out", .signal)],
                                           params: ["raw": .string("name,val\nkick,0.75\nsnare,0.4"), "row": .float(1), "col": .float(1)]))

    let pdID = try graph.add(NodeRecord(name: "pd1", kind: "pd", inputs: [Port("in", .signal)], outputs: [Port("out", .signal)],
                                        params: ["inlet": .float(0.4)]))

    let engine = SignalNodeEngine()
    engine.setPdSource("""
    #N canvas 0 50 450 300 12;
    #X obj 20 20 inlet~;
    #X obj 20 60 *~ 2.0;
    #X obj 20 100 clip~ 0 1;
    #X obj 20 140 outlet~;
    #X connect 0 0 1 0;
    #X connect 1 0 2 0;
    #X connect 2 0 3 0;
    """, for: pdID)

    _ = engine.evaluate(graph: graph.snapshot, time: 0.25, dt: 0.016, bpm: 120)
    let out1 = engine.evaluate(graph: graph.snapshot, time: 0.60, dt: 0.016, bpm: 120)

    #expect(abs((out1[lfoID] ?? -1) - 0.60) < 0.01)
    #expect(abs((out1[mathID] ?? -1) - 0.55) < 0.01)
    #expect((out1[smoothID] ?? 0) > 0)
    #expect(out1[triggerID] == 1.0) // saw crossed 0.5 between 0.25 and 0.60
    #expect(abs((out1[spreadID] ?? -1) - 0.5) < 0.001) // index 7 wraps mod 5 -> slice 2 of [0, 0.25, 0.5, 0.75, 1.0]
    #expect(abs((out1[tableID] ?? -1) - 0.75) < 0.001)
    #expect(abs((out1[pdID] ?? -1) - 0.8) < 0.001)

    // Verify 1D spread Cons, Concat, and Mirror recycling
    let s1 = SignalSpread.linear(from: 0, to: 1, count: 3) // [0, 0.5, 1]
    let consed = SignalSpread.cons(0.25, s1)
    #expect(consed.count == 4)
    #expect(abs(consed.slice(at: 0) - 0.25) < 0.001)
    #expect(SignalSpread.concat(s1, s1).count == 6)
    #expect(abs(s1.slice(at: 3, mode: .mirror) - 0.5) < 0.001)
}

@Test func patchbayStatePerLensPositionsAndCommandLogWork() throws {
    var state = PatchbayState()
    let id = NodeID()
    state.setPosition(Point2D(x: 10, y: 20), for: id, lens: .workbench)
    state.setPosition(Point2D(x: 340, y: 210), for: id, lens: .patchbay)

    #expect(state.position(for: id, lens: .workbench) == Point2D(x: 10, y: 20))
    #expect(state.position(for: id, lens: .patchbay) == Point2D(x: 340, y: 210))

    state.logCommand("krm connect a b inputImage")
    state.logCommand("krm bypass b on")
    #expect(state.commandLog.count == 2)
    #expect(state.commandLog.last?.command == "krm bypass b on")

    // Verify Bus resolves new signal & vision shorthands
    #expect(try Bus.address("sig.lfo1.out", nodes: [], audio: nil) == "/sig/lfo1/out")
    #expect(try Bus.address("vision.cam.x", nodes: [], audio: nil) == "/vision/track/cam/x")

    // Verify SignalHistory caps cleanly
    var hist = SignalHistory(capacity: 10)
    for i in 0..<25 { hist.record(Double(i) / 25.0, for: "k") }
    #expect(hist.trace(for: "k").count == 10)
}

@Test func masterClockTimeNodeAndUnboundedTimePatches() throws {
    var clock = MasterClock(bpm: 120, speed: 1.0, isPlaying: true)
    clock.step(dt: 0.5)
    #expect(abs(clock.seconds - 0.5) < 1e-6)
    #expect(abs(clock.beatsTotal - 1.0) < 1e-6)
    #expect(clock.beatPhase < 0.001)
    #expect(clock.formattedTime == "00:00.5")

    clock.speed = 2.0
    clock.step(dt: 1.0)
    #expect(abs(clock.seconds - 2.5) < 1e-6)

    clock.pause()
    clock.step(dt: 5.0)
    #expect(abs(clock.seconds - 2.5) < 1e-6)
    #expect(clock.deltaSeconds == 0)

    clock.play()
    clock.seek(seconds: 65.4)
    #expect(clock.formattedTime == "01:05.4")
    clock.reset()
    #expect(clock.seconds == 0)
    #expect(clock.frameIndex == 0)

    // Verify Bus resolves endless time.* shorthands (even when a node named "time" exists)
    #expect(try Bus.address("time.seconds", nodes: ["time", "clock"], audio: nil) == "/time/master/seconds")
    #expect(try Bus.address("clock.beat", nodes: ["time", "clock"], audio: nil) == "/time/clock/beat")
    #expect(try Bus.address("time.speed", nodes: ["time", "clock"], audio: nil) == "/node/time/speed")
    #expect(try Bus.address("time.beats", nodes: [], audio: nil) == "/time/master/beats")
    #expect(try Bus.address("time.frame", nodes: [], audio: nil) == "/time/master/frame")
    #expect(Theme.PatchbayNodeCategory.category(forKind: "time") == .control)

    var table = PatchTable()
    table.add(Patch(source: "/time/master/seconds", target: "/node/noise/phase"))
    table.add(Patch(source: "/sig/t1/out", target: "/node/ramp/phase"))
    let stepped = table.step(seconds: 0.016, unboundedSources: ["/sig/t1/out"]) { addr in
        switch addr {
        case "/time/master/seconds": return 42.5
        case "/sig/t1/out": return 12.25
        default: return nil
        }
    }
    #expect(stepped.count == 2)
    #expect(stepped[0].value == 42.5)
    #expect(stepped[1].value == 12.25)

    // Verify Time node evaluates seconds/beats/frames/paused cleanly in SignalNodeEngine
    var graph = Graph()
    let timeID = try graph.add(NodeRecord(name: "t1", kind: "time", outputs: [Port("out", .signal)],
                                          params: ["mode": .string("beats"), "speed": .float(0.5), "offset": .float(1.0), "paused": .bool(false)]))
    let engine = SignalNodeEngine()
    let eval1 = engine.evaluate(graph: graph.snapshot, time: 4.0, dt: 0.016, bpm: 120, frameIndex: 240)
    // 4s at 120 BPM = 8 beats * 0.5 + 1.0 = 5.0
    #expect(abs((eval1[timeID] ?? -1) - 5.0) < 1e-6)

    try graph.setParam(timeID, "paused", .bool(true))
    let eval2 = engine.evaluate(graph: graph.snapshot, time: 10.0, dt: 0.016, bpm: 120, frameIndex: 600)
    #expect(abs((eval2[timeID] ?? -1) - 5.0) < 1e-6)
}
