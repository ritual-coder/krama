import Darwin
import Foundation
import Testing
@testable import KramaCore

@Test func oscReadsMessagesAndBundles() throws {
    let one = OSC.message("/td/fader1", 0.25)
    #expect(one.count == 20)  // address padded to 12, ",f" to 4, the float 4
    #expect(OSC.messages(one).map(\.address) == ["/td/fader1"] && OSC.messages(one).map(\.value) == [0.25])

    // A bundle holding an int message (with a text argument first) and a true.
    func padded(_ s: String) -> [UInt8] { var b = Array(s.utf8) + [0]; while b.count % 4 != 0 { b.append(0) }; return b }
    let a = padded("/a") + padded(",si") + padded("hi") + [0, 0, 0, 7]
    let b = padded("/b") + padded(",T")
    var bundle = padded("#bundle") + [UInt8](repeating: 0, count: 8)
    for m in [a, b] { bundle += withUnsafeBytes(of: UInt32(m.count).bigEndian) { Array($0) } + m }
    let read = OSC.messages(Data(bundle))
    #expect(read.map(\.address) == ["/a", "/b"] && read.map(\.value) == [7, 1])

    #expect(OSC.messages(Data([1, 2, 3])).isEmpty)  // not OSC
    #expect(OSC.messages(Data(padded("/x") + padded(",f") + [0, 0])).isEmpty)  // cut short
}

@Test func oscShorthand() throws {
    #expect(try Bus.address("osc.td.fader1", nodes: [], audio: nil) == "/osc/td/fader1")
    #expect(try Bus.address("/osc/a.b", nodes: [], audio: nil) == "/osc/a.b")
    #expect(throws: ConfigError.self) { try Bus.address("osc.", nodes: [], audio: nil) }
    #expect(throws: ConfigError.self) { try Bus.address("osc.a..b", nodes: [], audio: nil) }
}

@Test func oscPortsInConfig() throws {
    let c = try KramaConfig(toml: "[osc]\nin_port = 7000\nout_port = 7001\n")
    #expect(c.oscInPort == 7000 && c.oscOutPort == 7001)
    #expect(try KramaConfig(toml: KramaConfig.template).oscInPort == 9000)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[osc]\nin_port = 80\n") }
}

/// Two links on this Mac, each sending to the other's port.
@Test func oscRoundTripOnThisMac() async throws {
    let a = try OSCLink(inPort: 19_310, outPort: 19_311)
    let b = try OSCLink(inPort: 19_311, outPort: 19_310)
    a.send("/td/fader1", 0.5)
    b.send("/back", 0.75)
    for _ in 0..<50 where b.value("/osc/td/fader1") == nil || a.value("/osc/back") == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(b.value("/osc/td/fader1") == 0.5 && a.value("/osc/back") == 0.75)
    #expect(b.moved == ["/osc/td/fader1"])
    #expect(throws: ConfigError.self) { try OSCLink(inPort: 19_310, outPort: 1) }  // port taken
}

@Test func nonFiniteOSCAndOverflowingNumbersNeverCrash() throws {
    // 1. Raw OSC NaN and Infinity floats are dropped cleanly by OSC.messages
    let nanPacket = OSC.message("/choice", Float.nan)
    let infPacket = OSC.message("/choice", Float.infinity)
    #expect(OSC.messages(nanPacket).isEmpty)
    #expect(OSC.messages(infPacket).isEmpty)

    // 2. PatchTable.step drops NaN/Inf even if injected directly into a choice-patched target
    var table = PatchTable()
    table.add(Patch(source: "/osc/choice", target: "/node/mix/layer1_blend"))
    let nanStep = table.step(seconds: 1.0 / 60.0) { _ in Double.nan }
    let infStep = table.step(seconds: 1.0 / 60.0) { _ in Double.infinity }
    #expect(nanStep.isEmpty)
    #expect(infStep.isEmpty)

    // 3. Overflowing config whole number throws ConfigError instead of trapping
    #expect(throws: ConfigError.self) {
        _ = try KramaConfig(toml: "[performance]\ntarget_fps = 99999999999999999999\n")
    }

    // 4. Non-finite workspace numbers do not trap during TOML load
    let ws = try StudioWorkspace(toml: """
    schema_version = 1
    [[deck_slots]]
    layer = inf
    column = nan
    """)
    #expect(ws.schemaVersion == 1)
}

@Test func oscOutSignalNodeSendsUDPPacketsOverNetworkFramework() async throws {
    let port: UInt16 = 19_412
    let receiver = try OSCLink(inPort: port, outPort: 19_413)

    var graph = Graph()
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    let oscPorts = SignalNodeEngine.defaultPorts(for: "osc-out")
    let valID = try graph.add(NodeRecord(
        name: "v1", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs,
        params: ["type": .string("Float"), "value": .float(0.75)]
    ))
    let oscID = try graph.add(NodeRecord(
        name: "osc1", kind: "osc-out", inputs: oscPorts.inputs, outputs: oscPorts.outputs,
        params: [
            "host": .string("127.0.0.1"),
            "port": .float(Double(port)),
            "address": .string("/krama/test_fader"),
            "type": .string("float"),
            "on_change": .bool(true),
            "enabled": .bool(true),
        ]
    ))
    try graph.connect(valID, "out", to: oscID, "in")

    let engine = SignalNodeEngine()
    defer { engine.resetState(for: oscID) }
    let out = engine.evaluate(graph: graph.snapshot, time: 0, dt: 1.0 / 60.0, bpm: 120)
    #expect(abs((out[oscID] ?? 0) - 0.75) < 1e-6)

    for _ in 0..<50 where receiver.value("/osc/krama/test_fader") == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(abs((receiver.value("/osc/krama/test_fader") ?? -1) - 0.75) < 1e-5)
}

@Test func artNetDMXNodeEncodes530BytePacketsAndSendsOverUDP() async throws {
    // 1. Verify exact 18-byte Art-Net OpDmx header + 512-channel payload
    let packet = ArtNet.dmxPacket(channels: [255, 128, 64, 1], universe: 3, subnet: 2, net: 1, sequence: 7)
    #expect(packet.count == 530)
    let raw = Array(packet)
    #expect(Array(raw[0..<8]) == [0x41, 0x72, 0x74, 0x2D, 0x4E, 0x65, 0x74, 0x00]) // "Art-Net\0"
    #expect(raw[8] == 0x00 && raw[9] == 0x50) // OpDmx 0x5000 little-endian
    #expect(raw[10] == 0x00 && raw[11] == 14) // ProtVer 14 big-endian
    #expect(raw[12] == 7)                     // sequence
    #expect(raw[14] == 0x23 && raw[15] == 1)  // SubUni=(2<<4)|3=0x23, Net=1
    #expect(raw[16] == 0x02 && raw[17] == 0x00) // Length 512 big-endian
    let parsed = try #require(ArtNet.parseDMXPacket(packet))
    #expect(parsed.net == 1 && parsed.subnet == 2 && parsed.universe == 3 && parsed.sequence == 7)
    #expect(parsed.channels.count == 512)
    #expect(parsed.channels[0] == 255 && parsed.channels[1] == 128 && parsed.channels[2] == 64 && parsed.channels[3] == 1)

    // 2. Real UDP loopback receive from `dmx` SignalNodeEngine node driven by a `spread`
    let port: UInt16 = 19_454
    let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    #expect(fd >= 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    } }
    #expect(bound == 0)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

    var graph = Graph()
    let spreadPorts = SignalNodeEngine.defaultPorts(for: "spread")
    let dmxPorts = SignalNodeEngine.defaultPorts(for: "dmx")
    let spreadID = try graph.add(NodeRecord(
        name: "sp1", kind: "spread", inputs: spreadPorts.inputs, outputs: spreadPorts.outputs,
        params: ["mode": .string("linear"), "count": .float(4), "from": .float(0), "to": .float(1)]
    ))
    let dmxID = try graph.add(NodeRecord(
        name: "dmx1", kind: "dmx", inputs: dmxPorts.inputs, outputs: dmxPorts.outputs,
        params: [
            "host": .string("127.0.0.1"),
            "port": .float(Double(port)),
            "net": .float(0), "subnet": .float(1), "universe": .float(2),
            "start_channel": .float(5),
            "master": .float(1.0),
            "blackout": .bool(false),
            "rate_hz": .float(40),
            "enabled": .bool(true),
        ]
    ))
    try graph.connect(spreadID, "out", to: dmxID, "in")

    let engine = SignalNodeEngine()
    defer { engine.resetState(for: dmxID) }
    _ = engine.evaluate(graph: graph.snapshot, time: 0.0, dt: 1.0 / 60.0, bpm: 120)

    var buf = [UInt8](repeating: 0, count: 1024)
    var received: Data?
    for _ in 0..<50 {
        let n = recv(fd, &buf, buf.count, 0)
        if n > 0 {
            received = Data(buf[..<n])
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    let rxData = try #require(received)
    let rx = try #require(ArtNet.parseDMXPacket(rxData))
    #expect(rx.net == 0 && rx.subnet == 1 && rx.universe == 2)
    // Spread linear(0..1, count: 4) = [0, 0.333, 0.667, 1.0] mapped to 1-based start_channel 5 (indices 4..7)
    #expect(rx.channels[3] == 0)
    #expect(rx.channels[4] == 0)
    #expect(rx.channels[5] == 85)
    #expect(rx.channels[6] == 170)
    #expect(rx.channels[7] == 255)
    #expect(engine.dataPreviews[dmxID] == "U0.1.2 @5 [0,85,170,255]")
}
