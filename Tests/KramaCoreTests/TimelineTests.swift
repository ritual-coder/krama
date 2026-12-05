import Foundation
import Testing
@testable import KramaCore

@Test func timelineBezierLinearEaseAndHoldCurvesEvaluateAccurately() throws {
    // 1. Cubic Bezier with asymmetric handles (fast rise then plateau) vs linear
    let k0 = TimelineKeyframe(
        time: 0.0,
        value: 0.0,
        interpolation: .bezier,
        inHandle: BezierHandle(dt: 0, dv: 0),
        outHandle: BezierHandle(dt: 0.2, dv: 0.9)
    )
    let k1 = TimelineKeyframe(
        time: 2.0,
        value: 1.0,
        interpolation: .bezier,
        inHandle: BezierHandle(dt: -1.0, dv: 0.0),
        outHandle: BezierHandle(dt: 0.2, dv: 0)
    )
    var track = TimelineTrack(name: "scale", address: "/node/s1/scale", keyframes: [k0, k1])
    #expect(abs((track.evaluate(at: 0.0) ?? -1) - 0.0) < 1e-6)
    #expect(abs((track.evaluate(at: 2.0) ?? -1) - 1.0) < 1e-6)
    // Because outHandle shoots upward early (dv = +0.9), midpoint value at t=1.0 is well above linear 0.5
    let mid = try #require(track.evaluate(at: 1.0))
    #expect(mid > 0.7 && mid < 1.05, "expected steep early Bezier rise, got \(mid)")

    // 2. Linear segment
    track.upsertKeyframe(TimelineKeyframe(time: 4.0, value: 0.0, interpolation: .hold))
    track.keyframes[1].interpolation = .linear
    #expect(abs((track.evaluate(at: 3.0) ?? -1) - 0.5) < 1e-6)

    // 3. Hold segment
    track.upsertKeyframe(TimelineKeyframe(time: 6.0, value: 1.0, interpolation: .linear))
    #expect(abs((track.evaluate(at: 5.5) ?? -1) - 0.0) < 1e-6)
    #expect(abs((track.evaluate(at: 6.0) ?? -1) - 1.0) < 1e-6)

    // 4. Out-of-bounds handle times clamp cleanly and never produce NaN
    let extreme0 = TimelineKeyframe(time: 0, value: 0, interpolation: .bezier, outHandle: BezierHandle(dt: 999, dv: 0.5))
    let extreme1 = TimelineKeyframe(time: 1, value: 1, interpolation: .bezier, inHandle: BezierHandle(dt: -999, dv: -0.5))
    let safeVal = TimelineTrack.evaluateCubicBezier(time: 0.5, from: extreme0, to: extreme1)
    #expect(safeVal.isFinite)
}

@Test func timelineInteractiveBusWaitAndConditionalJumpTriggersWork() throws {
    var tl = TimelineState(duration: 10.0, playhead: 0.0, isPlaying: true, loop: false)
    var tr = tl.addTrack(name: "glow", address: "/node/s1/glow", minValue: 0, maxValue: 1)
    tr.upsertKeyframe(TimelineKeyframe(time: 0.0, value: 0.0, interpolation: .linear))
    tr.upsertKeyframe(TimelineKeyframe(time: 10.0, value: 1.0, interpolation: .linear))
    tl.tracks[0] = tr

    // Place an interactive wait gate at t = 2.0s waiting for /audio/sub crossUp 0.6
    let waitGate = tl.addTrigger(TimelineTriggerMarker(
        name: "Wait Bass Drop",
        time: 2.0,
        condition: CueFollowTrigger(address: "/audio/sub", op: .crossUp, threshold: 0.6),
        action: .waitUntilMet
    ))

    var audioSub = 0.2
    let bus: (String) -> Double? = { addr in addr == "/audio/sub" ? audioSub : nil }

    // Advance from 0 -> 1.5s (before gate)
    for _ in 0..<15 { _ = tl.step(dt: 0.1, busValue: bus) }
    #expect(abs(tl.playhead - 1.5) < 1e-3)
    #expect(tl.waitingTriggerID == nil)

    // Cross t = 2.0s while audioSub is still 0.2 -> must pause at t = 2.0s waiting!
    for _ in 0..<10 { _ = tl.step(dt: 0.1, busValue: bus) }
    #expect(abs(tl.playhead - 2.0) < 1e-4)
    #expect(tl.waitingTriggerID == waitGate.id)

    // Still paused after more time passes without trigger
    let rWait = tl.step(dt: 0.2, busValue: bus)
    #expect(abs(tl.playhead - 2.0) < 1e-4)
    #expect(rWait.firedTriggers.isEmpty)
    #expect(abs((rWait.busUpdates["/node/s1/glow"] ?? -1) - 0.2) < 1e-3)

    // Bass hits 0.8 -> crossUp 0.6 fires and resumes playback!
    audioSub = 0.8
    let rFired = tl.step(dt: 0.1, busValue: bus)
    #expect(rFired.firedTriggers.count == 1)
    #expect(rFired.firedTriggers[0].id == waitGate.id)
    #expect(tl.waitingTriggerID == nil)
    #expect(tl.playhead > 2.0)

    // Test conditional jumpTo gate at t = 4.0s -> jumps back to 1.0s when /macro/a > 0.5
    _ = tl.addTrigger(TimelineTriggerMarker(
        name: "Loop Section",
        time: 4.0,
        condition: CueFollowTrigger(address: "/macro/a", op: .greater, threshold: 0.5),
        action: .jumpTo(1.0)
    ))
    tl.seek(to: 3.9)
    let rJump = tl.step(dt: 0.2, busValue: { $0 == "/macro/a" ? 0.9 : 0.1 })
    #expect(rJump.firedTriggers.count == 1)
    #expect(abs(tl.playhead - 1.0) < 1e-4)

    // Test manual releaseWait()
    tl.seek(to: 1.95)
    _ = tl.step(dt: 0.1, busValue: { _ in 0.1 })
    #expect(tl.waitingTriggerID == waitGate.id)
    let manuallyReleased = tl.releaseWait()
    #expect(manuallyReleased?.id == waitGate.id)
    #expect(tl.waitingTriggerID == nil)
}

@Test func timelinePersistsLosslesslyInStudioWorkspaceTOML() throws {
    var tl = TimelineState(duration: 24.0, playhead: 0, isPlaying: false, loop: true, speed: 1.5)
    var tr = tl.addTrack(name: "blur", address: "/node/b1/radius", minValue: 0, maxValue: 20)
    tr.upsertKeyframe(TimelineKeyframe(time: 0, value: 0, interpolation: .bezier, outHandle: BezierHandle(dt: 0.5, dv: 6.0)))
    tr.upsertKeyframe(TimelineKeyframe(time: 4.0, value: 12.0, interpolation: .easeInOut, inHandle: BezierHandle(dt: -0.8, dv: -2.0)))
    tl.tracks[0] = tr
    _ = tl.addTrigger(TimelineTriggerMarker(
        name: "Drop Gate",
        time: 3.0,
        condition: CueFollowTrigger(address: "/audio/bass", op: .crossUp, threshold: 0.7),
        action: .waitUntilMet,
        timeoutSeconds: 8.0
    ))

    let ws = StudioWorkspace(name: "Timeline Show", timeline: tl)
    let toml = ws.serialize()
    let parsed = try StudioWorkspace(toml: toml)
    #expect(parsed.timeline.duration == 24.0)
    #expect(parsed.timeline.speed == 1.5)
    #expect(parsed.timeline.tracks.count == 1)
    #expect(parsed.timeline.tracks[0].keyframes.count == 2)
    #expect(abs(parsed.timeline.tracks[0].keyframes[0].outHandle.dv - 6.0) < 1e-6)
    #expect(parsed.timeline.triggers.count == 1)
    #expect(parsed.timeline.triggers[0].condition.address == "/audio/bass")
    #expect(parsed.timeline.triggers[0].timeoutSeconds == 8.0)
}

@Test func timelineStopStaysInPlaceNodeCleanupAndUnsetMacroTriggerFire() throws {
    // 1. CueFollowOp accepts "above" / "below" aliases
    #expect(CueFollowOp.from(name: "above") == .greater)
    #expect(CueFollowOp.from(name: "below") == .less)

    // 2. Unset macro (/macro/b starts nil -> later becomes 0.8) fires both `above` and `crossUp` wait gates
    for op in [CueFollowOp.greater, CueFollowOp.crossUp] {
        var tl = TimelineState(duration: 10.0, playhead: 0.0, isPlaying: true, loop: false)
        let gate = tl.addTrigger(TimelineTriggerMarker(
            name: "Cue Gate",
            time: 3.0,
            condition: CueFollowTrigger(address: "/macro/b", op: op, threshold: 0.5),
            action: .waitUntilMet
        ))
        var macroB: Double? = nil
        let bus: (String) -> Double? = { $0 == "/macro/b" ? macroB : nil }

        // Advance past 3.0s while macroB is nil -> pauses at 3.0s waiting
        for _ in 0..<35 { _ = tl.step(dt: 0.1, busValue: bus) }
        #expect(abs(tl.playhead - 3.0) < 1e-4)
        #expect(tl.waitingTriggerID == gate.id)

        // Now macroB is set to 0.8 -> MUST fire and resume!
        macroB = 0.8
        let fired = tl.step(dt: 0.1, busValue: bus)
        #expect(fired.firedTriggers.count == 1)
        #expect(tl.waitingTriggerID == nil)
        #expect(tl.playhead > 3.0)
    }

    // 3. stop() keeps playhead in place; jumpToStart() -> 0, jumpToEnd() -> duration
    var tl = TimelineState(duration: 45.0, playhead: 12.5, isPlaying: true, loop: false)
    tl.stop()
    #expect(!tl.isPlaying)
    #expect(abs(tl.playhead - 12.5) < 1e-6)
    tl.jumpToEnd()
    #expect(abs(tl.playhead - 45.0) < 1e-6)
    tl.jumpToStart()
    #expect(abs(tl.playhead - 0.0) < 1e-6)

    // 4. removeNode() removes tracks & trigger gates tied to the deleted node, keeping others
    _ = tl.addTrack(name: "box.scale", address: "/node/box/scale", minValue: 0, maxValue: 5)
    _ = tl.addTrack(name: "macro.a", address: "/macro/a", minValue: 0, maxValue: 1)
    let boxGate = tl.addTrigger(TimelineTriggerMarker(
        name: "Box Gate",
        time: 2.0,
        condition: CueFollowTrigger(address: "/node/box/opacity", op: .greater, threshold: 0.5),
        action: .waitUntilMet
    ))
    _ = tl.addTrigger(TimelineTriggerMarker(
        name: "Macro Gate",
        time: 5.0,
        condition: CueFollowTrigger(address: "/macro/b", op: .greater, threshold: 0.5),
        action: .waitUntilMet
    ))
    tl.waitingTriggerID = boxGate.id

    #expect(tl.removeNode("box") == true)
    #expect(tl.tracks.map(\.address) == ["/macro/a"])
    #expect(tl.triggers.map(\.name) == ["Macro Gate"])
    #expect(tl.waitingTriggerID == nil)
}

@Test func timelineGestureRecordingOverdubReplaceArmingAndBezierSimplification() throws {
    // 1. Dense live gesture capture (120 sine-wave samples over 4s) -> RDP + Bezier fit
    var tl = TimelineState(duration: 10.0, playhead: 0.0, isPlaying: false, loop: false)
    tl.startRecording(startPlayback: true)
    #expect(tl.isRecording && tl.isPlaying)

    let totalSamples = 120
    for i in 0...totalSamples {
        let t = Double(i) / Double(totalSamples) * 4.0
        let v = 0.5 + 0.45 * sin(t * .pi * 0.5)
        tl.playhead = t
        _ = tl.recordSample(address: "/node/shader1/strength", name: "shader1.strength", value: v, minValue: 0, maxValue: 1, minInterval: 0.0)
    }
    let rawCount = try #require(tl.tracks.first?.keyframes.count)
    #expect(rawCount > 50)

    let simplifiedTracks = tl.stopRecording(simplify: true, epsilonNormalized: 0.01)
    #expect(!tl.isRecording)
    #expect(simplifiedTracks == 1)

    let simplified = try #require(tl.tracks.first)
    #expect(simplified.keyframes.count < rawCount / 3, "expected strong RDP thinning: \(rawCount) -> \(simplified.keyframes.count)")
    #expect(simplified.keyframes.allSatisfy { $0.interpolation == .bezier })

    // Verify simplified Bezier curve stays accurate across the whole 0..4s gesture
    for i in 0...40 {
        let t = Double(i) / 40.0 * 4.0
        let expected = 0.5 + 0.45 * sin(t * .pi * 0.5)
        let actual = try #require(simplified.evaluate(at: t))
        #expect(abs(actual - expected) < 0.035, "t=\(t): expected \(expected), got \(actual)")
    }

    // 2. Replace mode punches out old keyframes inside the new gesture span while keeping outside keyframes
    tl.recordMode = .replace
    tl.startRecording(startPlayback: true)
    for i in 0...20 {
        let t = 1.0 + Double(i) / 20.0 * 2.0  // overwrite [1.0, 3.0] with flat 0.2
        tl.playhead = t
        _ = tl.recordSample(address: "/node/shader1/strength", value: 0.2, minValue: 0, maxValue: 1, minInterval: 0.0)
    }
    _ = tl.stopRecording(simplify: true)
    let midReplaced = try #require(tl.tracks[0].evaluate(at: 2.0))
    #expect(abs(midReplaced - 0.2) < 0.02)

    // 3. Undo last take restores the pre-replace sine wave
    #expect(tl.canUndoRecordingTake)
    let undone = tl.undoLastRecordingTake()
    #expect(undone)
    let midRestored = try #require(tl.tracks[0].evaluate(at: 2.0))
    #expect(abs(midRestored - 0.5) < 0.05)

    // 4. Explicit track arming blocks unarmed addresses from recording
    let armedID = tl.tracks[0].id
    tl.toggleArm(trackID: armedID)
    tl.startRecording(startPlayback: true)
    tl.playhead = 1.0
    let unarmedAccepted = tl.recordSample(address: "/macro/unarmed", value: 0.9)
    let armedAccepted = tl.recordSample(address: "/node/shader1/strength", value: 0.7)
    #expect(unarmedAccepted == false)
    #expect(armedAccepted == true)
    _ = tl.stopRecording(simplify: false)
    #expect(tl.tracks.count == 1)

    // 5. Subset smooth interpolation (`onlyIDs`) simplifies only the selected region while preserving untouched keys
    var subTrack = TimelineTrack(name: "sub", address: "/macro/s", minValue: 0, maxValue: 1)
    let beforeKey = TimelineKeyframe(time: 0.0, value: 0.1, interpolation: .hold)
    let afterKey = TimelineKeyframe(time: 10.0, value: 0.9, interpolation: .hold)
    subTrack.upsertKeyframe(beforeKey, mergeTolerance: 0)
    subTrack.upsertKeyframe(afterKey, mergeTolerance: 0)
    var selectedSubset: Set<UUID> = []
    for i in 0...30 {
        let t = 2.0 + Double(i) / 30.0 * 4.0
        let v = 0.2 + 0.6 * (Double(i) / 30.0) + 0.004 * sin(Double(i)) // noisy ramp
        let kf = TimelineKeyframe(time: t, value: v, interpolation: .linear)
        selectedSubset.insert(kf.id)
        subTrack.upsertKeyframe(kf, mergeTolerance: 0)
    }
    #expect(subTrack.keyframes.count == 33)
    subTrack.simplifyAndFitBezier(onlyIDs: selectedSubset, epsilonNormalized: 0.03)
    // Untouched endpoints remain exact with their original `.hold` mode; noisy middle collapsed to clean Bezier!
    #expect(subTrack.keyframes.first?.id == beforeKey.id)
    #expect(subTrack.keyframes.first?.interpolation == .hold)
    #expect(subTrack.keyframes.last?.id == afterKey.id)
    #expect(subTrack.keyframes.last?.interpolation == .hold)
    #expect(subTrack.keyframes.count < 10, "expected subset thinning from 33 down to <10, got \(subTrack.keyframes.count)")
    let smoothedMiddle = subTrack.keyframes.dropFirst().dropLast()
    #expect(smoothedMiddle.allSatisfy { $0.interpolation == .bezier })
}
