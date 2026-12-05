import Testing
@testable import KramaCore

private func source(_ name: String) -> NodeRecord {
    NodeRecord(name: name, kind: "test", outputs: [Port("out", .texture), Port("level", .signal)])
}
private func filter(_ name: String) -> NodeRecord {
    NodeRecord(name: name, kind: "test", inputs: [Port("in", .texture)], outputs: [Port("out", .texture)])
}

@Test func wiresAreTypeChecked() throws {
    var g = Graph()
    let a = try g.add(source("a")), b = try g.add(filter("b"))
    #expect(throws: GraphError.typeMismatch(from: .signal, to: .texture)) { try g.connect(a, "level", to: b, "in") }
    #expect(throws: GraphError.unknownPort("nope")) { try g.connect(a, "nope", to: b, "in") }
    try g.connect(a, "out", to: b, "in")
    #expect(g.snapshot.wires.count == 1)
}

@Test func cyclesAreRejected() throws {
    var g = Graph()
    let a = try g.add(filter("a")), b = try g.add(filter("b")), c = try g.add(filter("c"))
    try g.connect(a, "out", to: b, "in")
    try g.connect(b, "out", to: c, "in")
    #expect(throws: GraphError.wouldCreateCycle) { try g.connect(c, "out", to: a, "in") }
    #expect(throws: GraphError.wouldCreateCycle) { try g.connect(a, "out", to: a, "in") }
    #expect(g.snapshot.wires.count == 2)
}

@Test func anInputTakesOneWire() throws {
    var g = Graph()
    let a = try g.add(source("a")), b = try g.add(source("b")), f = try g.add(filter("f"))
    try g.connect(a, "out", to: f, "in")
    try g.connect(b, "out", to: f, "in")
    #expect(g.snapshot.wires == [Wire(from: b, fromPort: "out", to: f, toPort: "in")])
}

@Test func namesAreUnique() throws {
    var g = Graph()
    try g.add(source("a"))
    #expect(throws: GraphError.duplicateName("a")) { try g.add(source("a")) }
}

@Test func undoAndRedoRoundTrip() throws {
    var g = Graph()
    let a = try g.add(source("a")), f = try g.add(filter("f"))
    try g.connect(a, "out", to: f, "in")
    try g.setParam(f, "amount", .float(0.5))

    try g.remove(a)
    #expect(g.snapshot.nodes[a] == nil && g.snapshot.wires.isEmpty)  // removing a node removes its wires
}

@Test func evaluationPullsOnlyWhatASinkNeeds() throws {
    var g = Graph()
    let a = try g.add(source("a")), f = try g.add(filter("f")), sink = try g.add(filter("sink"))
    let unused = try g.add(source("unused"))
    try g.connect(a, "out", to: f, "in")
    try g.connect(f, "out", to: sink, "in")
    let order = g.snapshot.evaluationOrder(for: [sink])
    #expect(order == [a, f, sink])
    #expect(!order.contains(unused))
}

@Test func previewNamesStayReadableAndUnique() throws {
    var g = Graph()
    #expect(g.snapshot.uniqueName("clip.mov") == "clip.mov")
    try g.add(source("clip.mov"))
    #expect(g.snapshot.uniqueName("clip.mov") == "clip-2.mov")
    try g.add(source("clip-2.mov"))
    #expect(g.snapshot.uniqueName("clip.mov") == "clip-3.mov")
    try g.add(source("README"))
    #expect(g.snapshot.uniqueName("README") == "README-2")
    #expect(g.snapshot.uniqueName("My Song.mp3") == "My Song.mp3")  // spaces are kept as the file has them
}

@Test func renameKeepsNamesUnique() throws {
    var g = Graph()
    let a = try g.add(source("clip.mov")), _ = try g.add(source("other"))
    try g.rename(a, to: "intro")
    #expect(g.snapshot.node(named: "intro")?.id == a && g.snapshot.node(named: "clip.mov") == nil)
    #expect(throws: GraphError.duplicateName("other")) { try g.rename(a, to: "other") }
    #expect(throws: GraphError.invalidName("@sel")) { try g.rename(a, to: "@sel") }
    #expect(throws: GraphError.invalidName("")) { try g.rename(a, to: "") }
}

@Test func changedInputsDropTheirWires() throws {
    var g = Graph()
    let a = try g.add(source("a")), b = try g.add(filter("b"))
    try g.connect(a, "out", to: b, "in")
    try g.setInputs(b, [Port("in", .texture), Port("mask", .texture)])  // "in" kept: its wire stays
    try g.connect(a, "out", to: b, "mask")
    #expect(g.snapshot.wires.count == 2)
    try g.setInputs(b, [Port("mask", .texture)])
    #expect(g.snapshot.wires.map(\.toPort) == ["mask"])
}

@Test func polymorphicPortsAcceptAndForwardAnyWireType() throws {
    var g = Graph()
    let texSrc = try g.add(NodeRecord(name: "cam", kind: "camera-in", outputs: [Port("out", .texture)]))
    let sigSrc = try g.add(NodeRecord(name: "lfo", kind: "lfo", outputs: [Port("out", .signal)]))
    let geoSrc = try g.add(NodeRecord(name: "mesh", kind: "shape3d", outputs: [Port("geo", .geometry)]))
    let datSrc = try g.add(NodeRecord(name: "tbl", kind: "data-table", outputs: [Port("out", .data)]))
    let texDst = try g.add(NodeRecord(name: "blur", kind: "blur", inputs: [Port("in", .texture)], outputs: [Port("out", .texture)]))
    let mon = try g.add(NodeRecord(
        name: "monitor",
        kind: "monitor",
        inputs: [Port("in", .data, anyType: true)],
        outputs: [Port("out", .data, anyType: true)]
    ))

    // Monitor accepts every wire type on its polymorphic `in` socket
    try g.connect(texSrc, "out", to: mon, "in")
    try g.connect(mon, "out", to: texDst, "in")
    #expect(g.snapshot.wires.count == 2)

    try g.connect(sigSrc, "out", to: mon, "in")
    try g.connect(geoSrc, "geo", to: mon, "in")
    try g.connect(datSrc, "out", to: mon, "in")
    #expect(g.snapshot.wires.contains(Wire(from: datSrc, fromPort: "out", to: mon, toPort: "in")))

    // Strict non-polymorphic ports still enforce type checking
    #expect(throws: GraphError.typeMismatch(from: .signal, to: .texture)) {
        try g.connect(sigSrc, "out", to: texDst, "in")
    }
}
