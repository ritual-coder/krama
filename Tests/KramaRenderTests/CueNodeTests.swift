import KramaCore
@testable import KramaRender
import Metal
import Testing

@MainActor @Test func cueNodeRendersStackAndTriggersSelection() throws {
    let context = try RenderContext()
    let cueNode = CueNode(id: NodeID(), context: context, width: 320, height: 180)
    var selected: Int?
    cueNode.onSelectCue = { num, _ in selected = num }

    let stack = CueStackState(
        cues: [
            CueItem(number: 1, name: "Intro", fadeSeconds: 1.0, targets: ["/node/a/opacity": .float(1)]),
            CueItem(number: 2, name: "Peak", fadeSeconds: 2.0, targets: ["/node/a/opacity": .float(0.5)], deckColumn: 1),
        ]
    )
    cueNode.updateDisplay(stack: stack)

    guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    cueNode.render(cb)
    cb.commit()
    cb.waitUntilCompleted()

    let tex = try #require(cueNode.outputTexture)
    #expect(tex.width == 320 && tex.height == 180)

    cueNode.setParam("cue", .float(2))
    #expect(selected == 2)
    #expect(cueNode.paramValue("cue") == .float(2))
}

@MainActor @Test func timelineNodeRendersCurvesTriggersAndControlsPlayback() throws {
    let context = try RenderContext()
    let node = TimelineNode(id: NodeID(), context: context, width: 320, height: 180)
    var playingState: Bool?
    var seekPos: Double?
    var released = false
    node.onSetPlaying = { playingState = $0 }
    node.onSeek = { seekPos = $0 }
    node.onReleaseWait = { released = true }

    let waitTrigger = TimelineTriggerMarker(
        name: "Drop Gate",
        time: 4.0,
        condition: CueFollowTrigger(address: "/audio/bass", op: .crossUp, threshold: 0.7),
        action: .waitUntilMet
    )
    var state = TimelineState(
        duration: 16.0,
        playhead: 4.0,
        isPlaying: true,
        tracks: [
            TimelineTrack(
                name: "Opacity",
                address: "/node/shader/opacity",
                keyframes: [
                    TimelineKeyframe(time: 0, value: 0, interpolation: .bezier, outHandle: BezierHandle(dt: 1.5, dv: 0.8)),
                    TimelineKeyframe(time: 4, value: 1, interpolation: .bezier, inHandle: BezierHandle(dt: -1.5, dv: -0.2)),
                ]
            ),
        ],
        triggers: [waitTrigger]
    )
    state.waitingTriggerID = waitTrigger.id
    node.updateDisplay(state: state)

    #expect(node.statusBadge?.contains("WAIT") == true)
    #expect(node.statusBadge?.contains("/audio/bass") == true)

    guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    node.render(cb)
    cb.commit()
    cb.waitUntilCompleted()

    let tex = try #require(node.outputTexture)
    #expect(tex.width == 320 && tex.height == 180)

    node.setParam("playing", .bool(false))
    #expect(playingState == false)
    #expect(node.paramValue("playing") == .bool(false))

    node.setParam("position", .float(6.5))
    #expect(seekPos == 6.5)
    #expect(node.paramValue("position") == .float(6.5))

    node.setParam("release_wait", .bool(true))
    #expect(released == true)

    var recFlag: Bool?
    node.onSetRecording = { recFlag = $0 }
    node.setParam("recording", .bool(true))
    #expect(recFlag == true)
    #expect(node.paramValue("recording") == .bool(true))
    #expect(node.statusBadge?.contains("REC") == true)
}

@MainActor @Test func cameraInNodeRendersStatusAndExposesIOParams() throws {
    let context = try RenderContext()
    let cam = CameraInNode(id: NodeID(), device: "Auto", context: context, startCapture: false)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "camera-in") == .io)
    #expect(Theme.PatchbayNodeCategory.io.menuKinds.contains("camera-in"))

    guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    cam.render(cb)
    cb.commit()
    cb.waitUntilCompleted()

    let tex = try #require(cam.outputTexture)
    #expect(tex.width == 640 && tex.height == 360)

    cam.setParam("mirror", .bool(false))
    cam.setParam("flip_y", .bool(true))
    cam.setParam("paused", .bool(true))
    #expect(cam.paramValue("mirror") == .bool(false))
    #expect(cam.paramValue("flip_y") == .bool(true))
    #expect(cam.paramValue("paused") == .bool(true))
    #expect(cam.statusBadge == "CAM · PAUSED")
    cam.stop()
    #expect(cam.statusBadge == "CAM · OFF")
}

@MainActor @Test func monitorNodeRendersAllPayloadFormatsAndPassesThroughTextureAndGeometry() throws {
    let context = try RenderContext()
    let mon = MonitorNode(id: NodeID(), context: context)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "monitor") == .data)
    #expect(Theme.PatchbayNodeCategory.data.menuKinds.contains("monitor"))
    #expect(mon.statusBadge == "MON · IDLE")

    func renderOnce() throws -> MTLTexture {
        guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
        mon.render(cb)
        cb.commit()
        cb.waitUntilCompleted()
        return try #require(mon.outputTexture)
    }

    // 1. Signal payload (Float64 / DMX / MIDI / Hex / sample log + crisp Patchbay card lines)
    mon.updatePayload(.signal(sourceName: "lfo", sourceKind: "lfo", portName: "out", value: 0.725, allPorts: [("out", 0.725), ("phase", 0.5)]), now: 1.0)
    #expect(mon.statusBadge?.contains("SIG") == true)
    #expect(mon.cardHeader.contains("lfo:out"))
    #expect(mon.cardLines.contains { $0.contains("DMX") && $0.contains("MIDI") })
    let sigTex = try renderOnce()
    #expect(sigTex.width > 0 && sigTex.height > 0)

    // 2. Spread payload
    mon.updatePayload(.spread(sourceName: "spread", sourceKind: "spread", portName: "out", values: [0.1, 0.5, 0.9, -0.2]), now: 1.1)
    #expect(mon.statusBadge?.contains("SPREAD") == true)
    _ = try renderOnce()

    // 3. Structured JSON/CSV Data payload
    mon.updatePayload(.data(sourceName: "tbl", sourceKind: "data-table", portName: "out", formatLabel: "CSV TABLE", rawText: "a,b\n1,2", tableRows: [["a", "b"], ["1", "2"]]), now: 1.2)
    #expect(mon.statusBadge?.contains("CSV TABLE") == true)
    _ = try renderOnce()

    // 4. Audio payload
    mon.updatePayload(.audio(sourceName: "track", sourceKind: "audio", portName: "out", rms: 0.42, bands: [("sub", 0.6), ("bass", 0.5), ("mid", 0.3), ("high", 0.2)]), now: 1.3)
    #expect(mon.statusBadge?.contains("AUD") == true)
    _ = try renderOnce()

    // 5. 3D Geometry payload + Houdini-style vertex spreadsheet + pass-through
    let scene = ModelSceneData(
        vertices: [ModelVertex(position: SIMD3<Float>(1, 2, 3), normal: SIMD3<Float>(0, 1, 0), uv: SIMD2<Float>(0.5, 0.5))],
        indices: [0, 1, 2],
        submeshes: [],
        materials: [],
        minBounds: SIMD3<Float>(-1, -1, -1),
        maxBounds: SIMD3<Float>(1, 1, 1),
        formatLabel: "OBJ"
    )
    mon.setPassThroughGeometry(scene, revision: 42)
    let sampleVerts = [MonitorVertexRow(index: 0, position: SIMD3<Float>(1, 2, 3), normal: SIMD3<Float>(0, 1, 0), uv: SIMD2<Float>(0.5, 0.5))]
    mon.updatePayload(.geometry(sourceName: "cube", sourceKind: "shape3d", portName: "geo", vertices: 24, triangles: 12, instances: 4, submeshes: 1, boundsMin: scene.minBounds, boundsMax: scene.maxBounds, fields: [("format", "OBJ")], sampleVertices: sampleVerts), now: 1.4)
    #expect(mon.outputGeometryRevision == 42)
    #expect(mon.outputGeometry.triangleCount == 1)
    #expect(mon.statusBadge?.contains("GEO") == true)
    #expect(mon.cardLines.contains { $0.contains("P0") })
    _ = try renderOnce()

    // 6. Live GPU Texture payload: default Data & Scopes renders analytical data (not a duplicate image!) while passThroughTexture preserves raw source
    let srcTex = try context.makeTarget(width: 256, height: 144)
    mon.updatePayload(.texture(sourceName: "cam", sourceKind: "camera-in", portName: "out", texture: srcTex), now: 1.5)
    #expect(mon.passThroughTexture === srcTex)
    #expect(mon.statusBadge?.contains("256×144") == true)
    let dataTex = try renderOnce()
    #expect(dataTex.width == 720 && dataTex.height == 460)
    // Second render reads back the completed GPU downsample for live channel stats + pixel matrix
    _ = try renderOnce()
    #expect(mon.cardLines.contains { $0.contains("R ") && $0.contains("G ") && $0.contains("B ") })

    // Switching to Image + HUD preserves native source resolution
    mon.setParam("view_mode", .string("Image + HUD"))
    let hudTex = try renderOnce()
    #expect(hudTex.width == 256 && hudTex.height == 144)

    // 7. Freeze holds display while keeping pass-through alive
    mon.setParam("freeze", .bool(true))
    #expect(mon.paramValue("freeze") == .bool(true))
    mon.updatePayload(.signal(sourceName: "lfo", sourceKind: "lfo", portName: "out", value: 99.0, allPorts: [("out", 99.0)]), now: 1.6)
    #expect(mon.statusBadge?.contains("256×144") == true)
}

@MainActor @Test func phase12LocalAINodesRenderAndExposeParams() throws {
    let context = try RenderContext()
    let srcTex = try context.makeTarget(width: 128, height: 72)

    // 1. MLXNode (Upscale 2x + Person Matte + VLM Caption mode)
    let mlx = MLXNode(id: NodeID(), context: context)
    mlx.setInputs(["in": srcTex])
    mlx.setParam("mode", .string("Upscale 2x"))
    #expect(mlx.paramValue("mode") == .string("Upscale 2x"))
    guard let cb1 = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    mlx.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let upTex = try #require(mlx.outputTexture)
    #expect(upTex.width == 256 && upTex.height == 144)
    #expect(mlx.statusBadge == "MLX · 2×")

    // 2. VisionPoseNode (Hand + Face + Body Pose landmark signals & overlay)
    let pose = VisionPoseNode(id: NodeID(), context: context)
    pose.setInputs(["in": srcTex])
    pose.setParam("mode", .string("All"))
    #expect(pose.paramValue("mode") == .string("All"))
    #expect(pose.signalValues().count == VisionPoseNode.outputSignalPortNames.count)
    guard let cb2 = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    pose.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    let poseTex = try #require(pose.outputTexture)
    #expect(poseTex.width == 128 && poseTex.height == 72)

    // 3. AgentNode (unified Local AI — no role dropdown, live apply_actions, run_now running status & console render)
    let agent = AgentNode(id: NodeID(), context: context)
    #expect(!agent.paramSpecs.contains { $0.name == "role" })
    #expect(agent.paramValue("apply_actions") == .bool(true))
    #expect(agent.paramValue("run_now") == .bool(false))
    agent.setParam("threshold", .float(0.65))
    agent.setParam("use_board_context", .bool(true))
    #expect(agent.paramValue("threshold") == .float(0.65))
    #expect(agent.cardHeader.contains("AI"))
    guard let cb3 = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
    agent.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    let agentTex = try #require(agent.outputTexture)
    #expect(agentTex.width == 680 && agentTex.height == 420)
}
