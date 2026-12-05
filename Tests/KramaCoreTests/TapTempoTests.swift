import KramaCore
import Testing

@Test func tapsGiveTheTempoAndAPauseStartsOver() {
    var tempo = TapTempo()
    let first = tempo.tap(at: 10)
    #expect(first == nil)  // one tap is not a tempo
    let second = tempo.tap(at: 10.5)
    #expect(second == 120)
    _ = tempo.tap(at: 11)
    let fourth = tempo.tap(at: 11.5)
    #expect(fourth == 120)
    let afterPause = tempo.tap(at: 20)  // more than two seconds later: a new count
    #expect(afterPause == nil)
    let slow = tempo.tap(at: 21)
    #expect(slow == 60)
}
