import Testing
@testable import KramaCore

@Test func measurementsSummariseInMilliseconds() throws {
    var m = Measurements(limit: 20)
    for i in 1...25 { m.add("frame", Double(i) / 1000) }  // 1...25 ms; the first five drop out
    let s = try #require(m.summary("frame"))
    #expect(s.count == 20 && s.max == 25 && s.average == 15.5 && s.p95 == 24)
    #expect(m.summary("gpu") == nil)
}
