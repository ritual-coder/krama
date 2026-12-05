import Foundation
import Testing
@testable import KramaCore

@Test func cueStackCrossfadesFloatsAndColors() {
    let c1 = CueItem(
        number: 1,
        name: "Blue",
        fadeSeconds: 0,
        targets: [
            "/node/s/level": .float(0.0),
            "/node/s/tint": .string("#000000"),
            "/node/s/on": .bool(false),
        ]
    )
    let c2 = CueItem(
        number: 2,
        name: "Red",
        fadeSeconds: 2.0,
        targets: [
            "/node/s/level": .float(1.0),
            "/node/s/tint": .string("#FF0000"),
            "/node/s/on": .bool(true),
        ]
    )

    var stack = CueStackState(cues: [c1, c2])
    let startVals: [String: ParamValue] = [
        "/node/s/level": .float(0.0),
        "/node/s/tint": .string("#000000"),
        "/node/s/on": .bool(false),
    ]

    let initRes = stack.go(index: 0, now: 0, currentValues: startVals)
    #expect(initRes.completedTransition)
    #expect(initRes.updates["/node/s/level"] == .float(0.0))

    let fadeStart = stack.next(now: 10.0, currentValues: startVals)
    #expect(fadeStart?.completedTransition == false)

    // Midpoint at t = 11.0 (progress = 0.5, smoothstep(0.5) = 0.5)
    let mid = stack.step(now: 11.0, busValue: { _ in nil }, currentValues: startVals)
    if case .float(let lvl)? = mid.updates["/node/s/level"] {
        #expect(abs(lvl - 0.5) < 0.01)
    } else {
        Issue.record("expected interpolated float")
    }
    if case .string(let hex)? = mid.updates["/node/s/tint"] {
        #expect(hex == "#800000", "expected halfway red, got \(hex)")
    } else {
        Issue.record("expected interpolated hex color")
    }
    #expect(mid.updates["/node/s/on"] == .bool(true))

    let end = stack.step(now: 12.0, busValue: { _ in nil }, currentValues: startVals)
    #expect(end.completedTransition)
    #expect(end.updates["/node/s/level"] == .float(1.0))
    #expect(end.updates["/node/s/tint"] == .string("#FF0000"))
}

@Test func cueFollowTriggersAdvanceOnBusThresholdAndOSC() {
    let c1 = CueItem(
        number: 1,
        name: "Wait Bass",
        fadeSeconds: 0,
        targets: ["/node/s/level": .float(0.2)],
        followTrigger: CueFollowTrigger(address: "/audio/a/bass", op: .crossUp, threshold: 0.7)
    )
    let c2 = CueItem(
        number: 2,
        name: "Drop",
        fadeSeconds: 0,
        targets: ["/node/s/level": .float(1.0)]
    )

    var stack = CueStackState(cues: [c1, c2])
    _ = stack.go(index: 0, now: 0, currentValues: [:])

    var bass = 0.3
    let r1 = stack.step(now: 0.1, busValue: { _ in bass }, currentValues: [:])
    #expect(r1.firedCue == nil)

    bass = 0.85
    let r2 = stack.step(now: 0.2, busValue: { _ in bass }, currentValues: [:])
    #expect(r2.firedCue?.number == 2)
    #expect(r2.updates["/node/s/level"] == .float(1.0))

    // Bare OSC trigger message (`/krama/cue/next` with empty `,` tags) is recognized by `OSC.triggers`.
    func padded(_ s: String) -> [UInt8] { var b = Array(s.utf8) + [0]; while b.count % 4 != 0 { b.append(0) }; return b }
    let bare = Data(padded("/krama/cue/next") + padded(","))
    let triggers = OSC.triggers(bare)
    #expect(triggers.count == 1 && triggers[0].address == "/krama/cue/next" && triggers[0].value == 1.0)
}

@Test func pipeAcceptsCueStage() throws {
    let plan = try PipeParser.parse("examples/plasma.glsl |> cue:show")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[1].kind == .cue)
    #expect(plan.stages[1].target == "show")
}

@Test func cueStackEvaluatesFollowTriggerDuringFadeAndRebasesClock() {
    let c1 = CueItem(
        number: 1,
        name: "Intro",
        fadeSeconds: 2.0,
        targets: ["/node/s/level": .float(0.2)],
        followTrigger: CueFollowTrigger(address: "/time/master/seconds", op: .greaterEqual, threshold: 1.0)
    )
    let c2 = CueItem(
        number: 2,
        name: "Verse",
        fadeSeconds: 0.5,
        targets: ["/node/s/level": .float(1.0)],
        autoFollowSeconds: 1.0
    )
    let c3 = CueItem(
        number: 3,
        name: "Chorus",
        fadeSeconds: 0.0,
        targets: ["/node/s/level": .float(0.6)]
    )

    var stack = CueStackState(cues: [c1, c2, c3])
    _ = stack.go(index: 0, now: 0.0, currentValues: ["/node/s/level": .float(0.0)])

    var masterSec = 0.5
    let midFade = stack.step(now: masterSec, busValue: { _ in masterSec }, currentValues: ["/node/s/level": .float(0.05)])
    #expect(midFade.firedCue == nil)

    // Trigger fires at t=1.0 even while cue 1's 2.0s fade is still active
    masterSec = 1.0
    let triggered = stack.step(now: masterSec, busValue: { _ in masterSec }, currentValues: ["/node/s/level": .float(0.1)])
    #expect(triggered.firedCue?.number == 2)

    // Complete cue 2's 0.5s fade at t=1.5, then rebase clock back to 0.0 (e.g. offline render start)
    _ = stack.step(now: 1.5, busValue: { _ in 1.5 }, currentValues: ["/node/s/level": .float(1.0)])
    stack.rebaseClock(to: 0.0)
    let beforeDelay = stack.step(now: 0.5, busValue: { _ in 0.5 }, currentValues: ["/node/s/level": .float(1.0)])
    #expect(beforeDelay.firedCue == nil)
    let afterDelay = stack.step(now: 1.0, busValue: { _ in 1.0 }, currentValues: ["/node/s/level": .float(1.0)])
    #expect(afterDelay.firedCue?.number == 3)
}
