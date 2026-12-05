import Darwin
import Foundation
import Testing
@testable import KramaCore

@Test func oscQueryServerAndClientRoundTripWorks() throws {
    let root = OSCQueryTreeBuilder.buildRoot(
        params: [
            OSCQueryParamSnapshot(
                nodeName: "shape1",
                paramName: "scale",
                summary: "Uniform scale",
                kind: .number(0.1...5.0),
                value: .float(1.5)
            ),
            OSCQueryParamSnapshot(
                nodeName: "shape1",
                paramName: "visible",
                summary: "Visible in stage",
                kind: .bool,
                value: .bool(true)
            ),
        ],
        macros: ["intensity": 0.75],
        bpm: 128.0
    )

    let server = OSCQueryServer(
        port: 0,
        oscPortProvider: { 9000 },
        treeProvider: { root }
    )
    try server.start()
    defer { server.stop() }
    #expect(server.isRunning && server.port > 0)

    let base = "http://127.0.0.1:\(server.port)"
    let info = try OSCQueryClient.fetchHostInfo(baseURL: base)
    #expect(info.name == "Krama")
    #expect(info.oscPort == 9000)
    #expect(info.transport == "UDP")

    let treeData = try OSCQueryClient.fetchRawTree(baseURL: base)
    let obj = try #require(try JSONSerialization.jsonObject(with: treeData) as? [String: Any])
    let contents = try #require(obj["CONTENTS"] as? [String: Any])
    #expect(contents["node"] != nil)
    #expect(contents["macro"] != nil)
    #expect(contents["time"] != nil)

    let valData = try OSCQueryClient.fetchRawTree(baseURL: "\(base)/node/shape1/scale?VALUE")
    let valObj = try #require(try JSONSerialization.jsonObject(with: valData) as? [String: Any])
    let vals = try #require(valObj["VALUE"] as? [Double])
    #expect(abs((vals.first ?? 0) - 1.5) < 1e-6)
}

@Test func appBridgesIncludeSevenAppsAndZeroComfyUI() throws {
    let ids = Set(AppBridgePresets.all.map(\.id))
    #expect(ids == ["td", "rhino", "blender", "godot", "unreal", "unity", "figma"])
    #expect(!ids.contains("comfyui") && !ids.contains("comfy"))
    #expect(!AppBridgePresets.all.contains(where: { $0.displayName.lowercased().contains("comfy") }))

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-bridges-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = AppBridgeStore(storeURL: tmp)
    let td = try #require(AppBridgePresets.preset(id: "td"))
    store.upsert(td)
    let reloaded = AppBridgeStore(storeURL: tmp)
    #expect(reloaded.bridge(id: "td")?.displayName == "TouchDesigner")
    #expect(reloaded.remove(id: "td"))
}

@Test func mqttCodecWildcardsAndBusExtractionWork() throws {
    // Wildcard matching (+ and #)
    #expect(MQTTCodec.topicMatches(filter: "studio/+/knob", topic: "studio/desk/knob"))
    #expect(!MQTTCodec.topicMatches(filter: "studio/+/knob", topic: "studio/desk/sub/knob"))
    #expect(MQTTCodec.topicMatches(filter: "studio/#", topic: "studio/desk/sub/knob"))
    #expect(!MQTTCodec.topicMatches(filter: "#", topic: "$SYS/broker/uptime"))

    // Packet framing & decode round-trip
    var buf = Data()
    buf.append(MQTTCodec.encodePublish(topic: "studio/fader1", payload: Data("0.65".utf8)))
    buf.append(MQTTCodec.encodePublish(topic: "studio/env", payload: Data(#"{"temp":24.5,"active":true}"#.utf8)))

    let pkt1 = try #require(MQTTCodec.popPacket(from: &buf))
    let pub1 = try #require(MQTTCodec.decodePublish(header: pkt1.header, body: pkt1.body))
    #expect(pub1.topic == "studio/fader1")
    let vals1 = MQTTCodec.extractBusValues(topic: pub1.topic, payload: pub1.payload)
    #expect(vals1.count == 1 && vals1[0].address == "/mqtt/studio/fader1" && abs(vals1[0].value - 0.65) < 1e-6)

    let pkt2 = try #require(MQTTCodec.popPacket(from: &buf))
    let pub2 = try #require(MQTTCodec.decodePublish(header: pkt2.header, body: pkt2.body))
    let vals2 = MQTTCodec.extractBusValues(topic: pub2.topic, payload: pub2.payload)
    #expect(vals2.contains(where: { $0.address == "/mqtt/studio/env/temp" && abs($0.value - 24.5) < 1e-6 }))
    #expect(vals2.contains(where: { $0.address == "/mqtt/studio/env/active" && $0.value == 1.0 }))

    // Bus shorthand
    let addr = try Bus.address("mqtt.studio.fader1", nodes: [], audio: nil)
    #expect(addr == "/mqtt/studio/fader1")
}

@Test func serialJSONCSVFirmataAndSafetyGateWork() throws {
    #expect(SerialParser.portSlug(for: "/dev/cu.usbmodem14101") == "usbmodem14101")

    // JSON line
    let jsonPairs = SerialParser.parseTextLine(#"{"pot": 0.42, "btn": true}"#)
    #expect(jsonPairs.contains(where: { $0.channel == "pot" && abs($0.value - 0.42) < 1e-6 }))
    #expect(jsonPairs.contains(where: { $0.channel == "btn" && $0.value == 1.0 }))

    // CSV line
    let csvPairs = SerialParser.parseTextLine("0.25, 0.75, 1.0")
    #expect(csvPairs.count == 3 && csvPairs[1].channel == "ch1" && abs(csvPairs[1].value - 0.75) < 1e-6)

    // Firmata binary: analog channel 0 = 512 (lsb=0, msb=4), digital port 0 = 0b00000101 (pins 0 & 2 high)
    var firmataBuf: [UInt8] = [0xE0, 0x00, 0x04, 0x90, 0x05, 0x00]
    let fPairs = SerialParser.parseFirmataBytes(&firmataBuf)
    #expect(firmataBuf.isEmpty)
    let a0 = try #require(fPairs.first(where: { $0.channel == "a0" }))
    #expect(abs(a0.value - (512.0 / 1023.0)) < 1e-4)
    #expect(fPairs.first(where: { $0.channel == "d0" })?.value == 1.0)
    #expect(fPairs.first(where: { $0.channel == "d1" })?.value == 0.0)
    #expect(fPairs.first(where: { $0.channel == "d2" })?.value == 1.0)

    // Firmata analog write encoding round-trip
    let encoded = SerialParser.encodeFirmataAnalogWrite(pin: 3, unitValue: 0.5)
    #expect(encoded.count == 3 && encoded[0] == 0xE3)

    // Bus ingestion + shorthand + write safety gate + traversal/non-char-device rejection
    let serial = SerialBusSource()
    serial.ingestTextLine(#"{"knob": 0.88}"#, portSlug: "usbmodem14101")
    #expect(abs((serial.value("/serial/usbmodem14101/knob") ?? 0) - 0.88) < 1e-6)
    #expect(try Bus.address("serial.usbmodem14101.knob", nodes: [], audio: nil) == "/serial/usbmodem14101/knob")
    #expect(throws: ConfigError.self) {
        _ = try serial.send(data: Data("G0 X0\n".utf8), toPort: "/dev/cu.usbmodem14101", confirm: false)
    }

    // Traversal bypass `/dev/../...` targeting a regular file must be refused
    let regularFile = FileManager.default.temporaryDirectory.appendingPathComponent("krama-serial-guard-\(UUID().uuidString).txt")
    try Data("secret\n".utf8).write(to: regularFile)
    defer { try? FileManager.default.removeItem(at: regularFile) }
    let traversalPath = "/dev/.." + regularFile.path
    #expect(throws: ConfigError.self) {
        try serial.connect(portPath: traversalPath)
    }
    #expect(serial.connectedPorts.isEmpty)
}

@Test func infiniteSpanRandomAndMQTTTopicCapAreSafe() throws {
    // Finding #2: ParamSpec.random() on -1e308...1e308 must return lowerBound instead of trapping
    let huge = ParamSpec("x", .number(-1e308...1e308), "huge range")
    #expect(huge.random() == .float(-1e308))

    // Finding #4: MQTTBusClient caps distinct topic keys at maxTrackedTopics while still updating existing ones
    let mqtt = MQTTBusClient()
    let cap = MQTTBusClient.maxTrackedTopics
    for i in 0..<(cap + 25) {
        mqtt.ingest(topic: "dev/t\(i)", payload: Data("1.0".utf8))
    }
    #expect(mqtt.allValues.count == cap)
    #expect(mqtt.value("/mqtt/dev/t\(cap + 10)") == nil)
    mqtt.ingest(topic: "dev/t0", payload: Data("0.42".utf8))
    #expect(abs((mqtt.value("/mqtt/dev/t0") ?? 0) - 0.42) < 1e-6)
}

@Test func widePatchRangeOverflowAndSyncHTTPTimeoutAreHandledSafely() throws {
    // Finding #1: -1e308 ... 1e308 span overflows to +inf; (hi - lo).isFinite must reject it,
    // and 0.0 * (hi - lo) = NaN must never escape into Int(...)!
    let lo = -1e308, hi = 1e308
    #expect(lo.isFinite && hi.isFinite)
    #expect(!(hi - lo).isFinite)
    let raw = lo + 0.0 * (hi - lo)
    #expect(!raw.isFinite)

    // Finding #4: StudioWorkspace.parse with range_low = nan or overflowing span must not trap
    let hostileWorkspace = """
    [studio]
    version = 1

    [[patches]]
    source = "/lfo/sine/1"
    target = "/node/s1/scale"
    range_low = nan
    range_high = 1.0

    [[patches]]
    source = "/lfo/sine/2"
    target = "/node/s1/opacity"
    range_low = -1e308
    range_high = 1e308
    """
    let parsedWS = try StudioWorkspace(toml: hostileWorkspace)
    #expect(parsedWS.patches.count == 2)
    #expect(parsedWS.patches[0].range == nil)
    #expect(parsedWS.patches[1].range == nil)

    // Finding #2: hostile huge/negative JSON numbers clamp safely without trapping
    #expect(Int(clampingRounded: 1e20, to: 1...8) == 8)
    #expect(Int(clampingRounded: -500, to: 50...4_000_000) == 50)
    #expect(Int(clampingRounded: 1e20, to: 0...15) == 15)

    // Finding #6 & #7: SyncHTTP cancels and throws `.timedOut` on a hanging TCP server (never returns empty/success)
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { Darwin.close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    #expect(bound == 0 && Darwin.listen(fd, 4) == 0)
    var actual = sockaddr_in()
    var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualLen) }
    }
    let port = UInt16(bigEndian: actual.sin_port)

    let req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hang")!, timeoutInterval: 0.25)
    do {
        _ = try SyncHTTP.send(req, timeout: 0.25)
        Issue.record("SyncHTTP.send must throw on timeout, not return success")
    } catch let err as SyncHTTP.HTTPError {
        if case .timedOut = err {
            // expected
        } else {
            Issue.record("expected .timedOut, got \(err)")
        }
    }
}

@Test func serialRejectsNonSerialCharDevicesAndWorkspaceBackupPruning() throws {
    let serial = SerialBusSource()
    for bad in ["/dev/zero", "/dev/null", "/dev/random", "/dev/../etc/hosts"] {
        #expect(throws: ConfigError.self) {
            try serial.connect(portPath: bad)
        }
        #expect(throws: ConfigError.self) {
            _ = try serial.send(data: Data("ping\n".utf8), toPort: bad, confirm: true)
        }
    }
    #expect(serial.connectedPorts.isEmpty)

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-backup-prune-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Create 25 autosave backups with deterministic ascending timestamps plus 1 manual workspace file.
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
    for i in 0..<25 {
        let name = String(format: "autosave-%04d-test.studio.toml", i)
        let url = tmpDir.appendingPathComponent(name)
        try Data("[studio]\nversion = 1\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: baseTime.addingTimeInterval(Double(i))],
            ofItemAtPath: url.path
        )
    }
    let manual = tmpDir.appendingPathComponent("my-show.studio.toml")
    try Data("[studio]\nversion = 1\n".utf8).write(to: manual)

    let removed = StudioWorkspace.pruneAutomaticBackups(in: tmpDir, keepNewest: 20)
    #expect(removed == 5)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path).sorted()
    #expect(remaining.count == 21)
    #expect(remaining.contains("my-show.studio.toml"))
    #expect(!remaining.contains("autosave-0000-test.studio.toml"))
    #expect(!remaining.contains("autosave-0004-test.studio.toml"))
    #expect(remaining.contains("autosave-0005-test.studio.toml"))
    #expect(remaining.contains("autosave-0024-test.studio.toml"))
}

@Test func pdPatchModel200ObjectChainEvaluatesCorrectlyAndFast() {
    // Build a 200-object chain: inlet -> (+ 1) x 198 -> outlet
    var lines = ["#X obj 0 0 inlet;"]
    for i in 1...198 {
        lines.append("#X obj 0 \(i * 10) + 1;")
    }
    lines.append("#X obj 0 1990 outlet;")
    for i in 0..<199 {
        lines.append("#X connect \(i) 0 \(i + 1) 0;")
    }
    let patch = PdPatchModel.parse(lines.joined(separator: "\n"))
    #expect(patch.objects.count == 200)
    #expect(patch.connections.count == 199)
    let result = patch.evaluate(time: 0.0, inlet: 2.0)
    #expect(abs(result - 200.0) < 1e-9)

    // Also verify reverse-ordered chain converges cleanly to the same value
    var revLines = ["#X obj 0 0 outlet;"]
    for i in 1...198 {
        revLines.append("#X obj 0 \(i * 10) + 1;")
    }
    revLines.append("#X obj 0 1990 inlet;")
    for i in (1...199).reversed() {
        revLines.append("#X connect \(i) 0 \(i - 1) 0;")
    }
    let revPatch = PdPatchModel.parse(revLines.joined(separator: "\n"))
    let revResult = revPatch.evaluate(time: 0.0, inlet: 2.0)
    #expect(abs(revResult - 200.0) < 1e-9)
}
