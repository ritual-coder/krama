import Foundation
import Testing
@testable import KramaCore

@Test func learnPicksTheControlMovedAfterItBegan() {
    let t0 = Date(timeIntervalSince1970: 1000)
    // An LFO streaming from another app, and a knob last moved a minute ago.
    let learner = Learner(target: "/node/a/x", changes: ["/osc/lfo": t0.addingTimeInterval(-0.1), "/midi/k/ch1/cc1": t0.addingTimeInterval(-60)], now: t0)
    let moved = ["/osc/lfo": t0.addingTimeInterval(2), "/midi/k/ch1/cc1": t0.addingTimeInterval(1), "/osc/fader": t0.addingTimeInterval(1.5)]
    #expect(learner.pick(moved, now: t0.addingTimeInterval(2)) == "/osc/fader")  // the newest that is not the stream
}

@Test func learnTakesALoneStreamWhenNothingElseMoves() {
    let t0 = Date(timeIntervalSince1970: 1000)
    let learner = Learner(target: "/node/a/x", changes: ["/osc/lfo": t0.addingTimeInterval(-0.1)], now: t0)
    let streaming = ["/osc/lfo": t0.addingTimeInterval(0.3)]
    #expect(learner.pick(streaming, now: t0.addingTimeInterval(0.3)) == nil)  // a moment to move something else
    #expect(learner.pick(["/osc/lfo": t0.addingTimeInterval(0.6)], now: t0.addingTimeInterval(0.6)) == "/osc/lfo")

    let two = Learner(target: "/node/a/x", changes: ["/osc/lfo": t0.addingTimeInterval(-0.1), "/osc/lfo2": t0.addingTimeInterval(-0.1)], now: t0)
    #expect(two.pick(["/osc/lfo": t0.addingTimeInterval(0.9), "/osc/lfo2": t0.addingTimeInterval(0.9)], now: t0.addingTimeInterval(0.9)) == nil)  // which one? keep waiting
}
