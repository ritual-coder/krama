import Testing
@testable import KramaCore

@Test func quantizedLaunchWaitsForClockBoundary() {
    var deck = ShowDeckState(layers: 2, columns: 3)
    deck.setClip(ShowDeckState.Clip(title: "A", quantize: .bar1), layer: 0, column: 0)
    deck.setClip(ShowDeckState.Clip(title: "B", quantize: .beat1), layer: 1, column: 0)
    deck.setClip(ShowDeckState.Clip(title: "C", quantize: .free), layer: 0, column: 1)

    // Immediate launch bypasses clock queue.
    let immediate = deck.launch(layer: 0, column: 1, currentBeat: 1.2)
    #expect(immediate.count == 1)
    #expect(deck.layers[0].activeColumn == 1)

    // Quantized 1-bar launch queued from beat 1.2 waits until beat 4.0.
    let queued = deck.launch(layer: 0, column: 0, currentBeat: 1.2)
    #expect(queued.isEmpty)
    #expect(deck.layers[0].queued?.targetBeat == 4.0)
    #expect(deck.advanceClock(currentBeat: 3.9).isEmpty)

    let fired = deck.advanceClock(currentBeat: 4.0)
    #expect(fired == [ShowDeckState.LaunchEvent(layer: 0, column: 0, isPreview: false)])
    #expect(deck.layers[0].activeColumn == 0)
    #expect(deck.layers[0].queued == nil)
}

@Test func columnLaunchAutopilotBeatSyncAndBlindPreview() {
    var deck = ShowDeckState(layers: 2, columns: 4)
    deck.setClip(ShowDeckState.Clip(title: "L1C1", quantize: .free, autopilot: .next), layer: 0, column: 0)
    deck.setClip(ShowDeckState.Clip(title: "L1C3", quantize: .free, autopilot: .first), layer: 0, column: 2)
    deck.setClip(ShowDeckState.Clip(title: "L2C1", quantize: .free), layer: 1, column: 0)

    // Launch column 0 across both layers.
    let colFired = deck.launchColumn(0, currentBeat: 0)
    #expect(colFired.count == 2)
    #expect(deck.layers[0].activeColumn == 0)
    #expect(deck.layers[1].activeColumn == 0)

    // Autopilot `.next` skips empty column 1 and lands on populated column 2.
    let autoFired = deck.clipEnded(layer: 0, currentBeat: 4.0)
    #expect(autoFired.count == 1)
    #expect(deck.layers[0].activeColumn == 2)

    // Blind Preview keeps live Program on column 2 while staging column 0 in Preview.
    deck.blindPreview = true
    _ = deck.launch(layer: 0, column: 0, currentBeat: 5.0)
    #expect(deck.layers[0].activeColumn == 2)
    #expect(deck.layers[0].previewColumn == 0)
    #expect(deck.effectiveColumn(layer: 0, preview: true) == 0)

    // Take Preview -> Program commits staged column 0 cleanly.
    let taken = deck.takePreviewToProgram()
    #expect(taken.count == 1)
    #expect(deck.layers[0].activeColumn == 0)
    #expect(deck.layers[0].previewColumn == nil)

    // Beat-matched video loop speed scaling: 4-second clip over 8 beats at 120 BPM = 1.0x;
    // at 180 BPM (8 beats = 2.666s) speed scales up to 1.5x.
    let speed120 = ShowDeckState.beatSyncedSpeed(durationSeconds: 4.0, bpm: 120.0, targetBeats: 8.0)
    let speed180 = ShowDeckState.beatSyncedSpeed(durationSeconds: 4.0, bpm: 180.0, targetBeats: 8.0)
    #expect(abs(speed120 - 1.0) < 0.001)
    #expect(abs(speed180 - 1.5) < 0.001)
}

@Test func pipeAcceptsMixStage() throws {
    let plan = try PipeParser.parse("clip.mov |> mix:master")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[1].kind == .mix)
    #expect(plan.stages[1].target == "master")
}
