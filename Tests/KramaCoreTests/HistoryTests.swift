import Testing
@testable import KramaCore

@Test func historySkipsUnchangedSnapshotsAndKeepsTheLimit() {
    var history = History(limit: 3)
    #expect(history.record(node: "a", reason: "shader compiled", values: ["x": .float(1)], source: "v1") != nil)
    #expect(history.record(node: "a", reason: "before randomize", values: ["x": .float(1)], source: "v1") == nil)  // same as last
    #expect(history.record(node: "b", reason: "saved", values: ["x": .float(1)]) != nil)  // another node
    #expect(history.record(node: "a", reason: "randomized", values: ["x": .float(2)], source: "v1")?.number == 3)
    #expect(history.record(node: "a", reason: "shader compiled", values: ["x": .float(2)], source: "v2")?.number == 4)  // source changed
    #expect(history.entries.map(\.number) == [2, 3, 4])  // the oldest went
    #expect(history.entries(for: "a").map(\.number) == [4, 3])  // newest first
    history.renameNode("a", to: "c")
    #expect(history.entries(for: "c").count == 2 && history.entries(for: "a").isEmpty)
    #expect(history.entry(3)?.values == ["x": .float(2)])
}

@Test func namedSnapshotsAreKeptEvenWhenUnchanged() throws {
    var history = History()
    history.record(node: "a", reason: "shader compiled", values: ["x": .float(1)])
    let recorded = history.record(node: "a", reason: "saved", values: ["x": .float(1)], name: "calm")
    let saved = try #require(recorded)
    #expect(saved.name == "calm" && history.entries.count == 2)
    let renamed = history.rename(1, to: "first")
    #expect(renamed && history.entry(1)?.name == "first")
    let cleared = history.rename(1, to: "")
    #expect(cleared && history.entry(1)?.name == nil)
    let missing = history.rename(99, to: "x")
    #expect(!missing)
}

@Test func snapshotsCanBeDeleted() {
    var history = History()
    history.record(node: "a", reason: "saved", values: ["x": .float(1)], name: "one")
    history.record(node: "a", reason: "saved", values: ["x": .float(2)], name: "two")
    let removed = history.remove(1)
    #expect(removed && history.entry(1) == nil && history.entry(2)?.name == "two")
    let again = history.remove(1)
    #expect(!again)
    let next = history.record(node: "a", reason: "saved", values: ["x": .float(3)], name: "three")
    #expect(next?.number == 3)  // numbers are not reused
}
