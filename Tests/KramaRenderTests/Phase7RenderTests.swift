import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

@MainActor
@Test func signalTileVisionAndGroupNodesRenderTextures() throws {
    let context = try RenderContext()

    // 1. SignalTileNode renders oscilloscope & spread bars
    let tile = SignalTileNode(id: NodeID(), kind: "spread", context: context)
    tile.spreadValues = [0.2, 0.5, 0.8, 1.0, 0.4]
    tile.currentValue = 0.8
    let cb1 = try #require(context.queue.makeCommandBuffer())
    tile.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let tileTex = try #require(tile.outputTexture)
    #expect(tileTex.width == 320 && tileTex.height == 180)

    // 2. VisionTrackerNode accepts an input texture, draws overlay, and exposes bus signals
    let srcTex = try context.makeTarget(width: 128, height: 72)
    let bpr = 128 * 4
    var pixels = [UInt8](repeating: 40, count: bpr * 72)
    for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
    srcTex.replace(region: MTLRegionMake2D(0, 0, 128, 72), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bpr)

    let vision = VisionTrackerNode(id: NodeID(), context: context)
    vision.setParam("seed_x", .float(0.4))
    vision.setParam("seed_y", .float(0.6))
    vision.setInputs(["in": srcTex])
    let cb2 = try #require(context.queue.makeCommandBuffer())
    vision.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    let visTex = try #require(vision.outputTexture)
    #expect(visTex.width == 128 && visTex.height == 72)
    let sigs = vision.signalValues()
    #expect(abs((sigs["x"] ?? -1) - 0.4) < 0.05)
    #expect(abs((sigs["y"] ?? -1) - 0.6) < 0.05)

    // 3. GroupNode mirrors upstream/member output texture cleanly
    let group = GroupNode(id: NodeID(), name: "fx-stack", memberIDs: [], context: context)
    group.setInputs(["in": visTex])
    let cb3 = try #require(context.queue.makeCommandBuffer())
    group.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    let groupTex = try #require(group.outputTexture)
    #expect(groupTex.width == 128 && groupTex.height == 72)
}

@MainActor
@Test func noiseNodeGeneratesPerlinSimplexCellularIn1DAnd2D() throws {
    let context = try RenderContext()
    let noise = NoiseNode(id: NodeID(), context: context)
    #expect(noise.paramValue("algorithm") == .string("simplex"))
    #expect(noise.paramValue("period") == .float(1.0))
    #expect(noise.paramValue("spread") == .float(2.0))
    #expect(noise.paramValue("amplitude") == .float(1.0))
    #expect(noise.paramValue("exponent") == .float(1.0))
    #expect(noise.paramSpecs.first(where: { $0.name == "harmonics" })?.step == 1)
    #expect(noise.paramSpecs.first(where: { $0.name == "phase" })?.unbounded == true)

    // Verify unbounded endless phase values work without clamping
    noise.setParam("phase", .float(12500.25))
    #expect(noise.paramValue("phase") == .float(12500.25))
    let sigA = noise.signalValue
    noise.setParam("phase", .float(-9876.5))
    #expect(noise.paramValue("phase") == .float(-9876.5))
    let sigB = noise.signalValue
    #expect((0.0...1.0).contains(sigA))
    #expect((0.0...1.0).contains(sigB))
    #expect(sigA != sigB)

    // Verify all 3 algorithms render non-constant GPU textures in 2D and 1D modes
    noise.setParam("period", .float(0.35))
    noise.setParam("harmonics", .float(4))
    for (dim, algo) in [("2D", "simplex"), ("2D", "perlin"), ("2D", "cellular"), ("1D", "simplex")] {
        noise.setParam("dimension", .string(dim))
        noise.setParam("algorithm", .string(algo))
        let cb = try #require(context.queue.makeCommandBuffer())
        noise.render(cb)
        cb.commit()
        cb.waitUntilCompleted()

        let tex = try #require(noise.outputTexture)
        var bytes = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&bytes, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        var minLum: UInt8 = 255
        var maxLum: UInt8 = 0
        for i in stride(from: 0, to: bytes.count, by: 64) {
            minLum = min(minLum, bytes[i])
            maxLum = max(maxLum, bytes[i])
        }
        #expect(maxLum > minLum, "Expected spatial noise contrast for \(dim) \(algo)")
    }
}

@MainActor
@Test func rampNodeRendersAllGeometriesHybridStopsAndTextureLUT() throws {
    let context = try RenderContext()
    let ramp = RampNode(id: NodeID(), context: context)
    #expect(ramp.paramValue("type") == .string("horizontal"))
    #expect(ramp.paramValue("start_color") == .string("#000000"))
    #expect(ramp.paramValue("end_color") == .string("#FFFFFF"))
    #expect(ramp.paramSpecs.first(where: { $0.name == "phase" })?.unbounded == true)

    // Hybrid stops sync: updating stops syncs start_color / end_color and vice versa.
    ramp.setParam("stops", .string("0:#FF0000,0.5:#00FF00,1:#0000FF"))
    #expect(ramp.paramValue("start_color") == .string("#FF0000"))
    #expect(ramp.paramValue("end_color") == .string("#0000FF"))
    ramp.setParam("start_color", .string("#112233"))
    ramp.setParam("end_color", .string("#AABBCC"))
    if case .string(let synced)? = ramp.paramValue("stops") {
        #expect(synced.contains("#112233"))
        #expect(synced.contains("#00FF00"))
        #expect(synced.contains("#AABBCC"))
    } else {
        Issue.record("Expected stops string after endpoint update")
    }

    // All 4 spatial types render distinct gradients.
    ramp.setParam("stops", .string("0:#000000,1:#FFFFFF"))
    for kind in ["horizontal", "vertical", "radial", "circular"] {
        ramp.setParam("type", .string(kind))
        let cb = try #require(context.queue.makeCommandBuffer())
        ramp.render(cb)
        cb.commit()
        cb.waitUntilCompleted()

        let tex = try #require(ramp.outputTexture)
        var bytes = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&bytes, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        var minLum: UInt8 = 255
        var maxLum: UInt8 = 0
        for i in stride(from: 0, to: bytes.count, by: 64) {
            minLum = min(minLum, bytes[i])
            maxLum = max(maxLum, bytes[i])
        }
        #expect(maxLum > minLum, "Expected gradient range for ramp type \(kind)")
    }

    // LUT remapping (`in` texture connected): feed Noise into Ramp with distinct start/end colors.
    let noise = NoiseNode(id: NodeID(), context: context)
    noise.setParam("period", .float(0.3))
    let cb1 = try #require(context.queue.makeCommandBuffer())
    noise.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()

    ramp.setParam("stops", .string("0:#0000FF,1:#FF0000"))
    ramp.setParam("interpolation", .string("step"))
    ramp.setParam("color_space", .string("oklab"))
    ramp.setParam("extend", .string("mirror"))
    ramp.setInputs(["in": try #require(noise.outputTexture)])
    let cb2 = try #require(context.queue.makeCommandBuffer())
    ramp.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()

    let outTex = try #require(ramp.outputTexture)
    var lutBytes = [UInt8](repeating: 0, count: outTex.width * outTex.height * 4)
    outTex.getBytes(&lutBytes, bytesPerRow: outTex.width * 4, from: MTLRegionMake2D(0, 0, outTex.width, outTex.height), mipmapLevel: 0)
    // BGRA8: B = [0], R = [2]. Every pixel in step LUT with two stops should match blue-dominant start or red-dominant end.
    var hasBlueStop = false
    for i in stride(from: 0, to: lutBytes.count, by: 16) {
        if lutBytes[i] > 200 && lutBytes[i + 2] < 20 {
            hasBlueStop = true
            break
        }
    }
    #expect(hasBlueStop, "Expected LUT remap pixels to include blue start stop")

    // Unbounded endless phase updates scalar signalValue cleanly.
    ramp.setParam("interpolation", .string("linear"))
    ramp.setParam("extend", .string("repeat"))
    ramp.setParam("phase", .float(1024.25))
    let sig1 = ramp.signalValue
    ramp.setParam("phase", .float(1024.75))
    let sig2 = ramp.signalValue
    #expect((0.0...1.0).contains(sig1))
    #expect((0.0...1.0).contains(sig2))
    #expect(sig1 != sig2)
}

@MainActor
@Test func shaderNodeFollowsMasterClockPlayPauseAndReset() throws {
    let context = try RenderContext()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-masterclock-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let shaderURL = dir.appendingPathComponent("clock_test.metal")
    let source = """
    float4 krama(float2 uv, KramaInfo k) {
        float v = clamp(k.time, 0.0, 1.0);
        return float4(v, v, v, 1.0);
    }
    """
    try source.write(to: shaderURL, atomically: true, encoding: .utf8)
    let shader = try ShaderNode(id: NodeID(), url: shaderURL, context: context)
    defer { shader.stop() }

    // 1. MasterClock advancing by 0.5s puts TIME=0.5 (~128 in BGRA8).
    shader.syncMasterClock(delta: 0.5, playing: true, resetRevision: 0)
    let cb1 = try #require(context.queue.makeCommandBuffer())
    shader.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()

    let tex1 = try #require(shader.outputTexture)
    var p1 = [UInt8](repeating: 0, count: 4)
    tex1.getBytes(&p1, bytesPerRow: 4, from: MTLRegionMake2D(tex1.width / 2, tex1.height / 2, 1, 1), mipmapLevel: 0)
    #expect(p1[0] >= 115 && p1[0] <= 140)

    // 2. Paused MasterClock stops shader needsRender & holds TIME.
    shader.syncMasterClock(delta: 0.0, playing: false, resetRevision: 0)
    #expect(!shader.needsRender)

    // 3. Reset revision bumps shader time back to 0.
    shader.syncMasterClock(delta: 0.0, playing: true, resetRevision: 1)
    #expect(shader.needsRender)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    shader.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()

    let tex2 = try #require(shader.outputTexture)
    var p2 = [UInt8](repeating: 0, count: 4)
    tex2.getBytes(&p2, bytesPerRow: 4, from: MTLRegionMake2D(tex2.width / 2, tex2.height / 2, 1, 1), mipmapLevel: 0)
    #expect(p2[0] == 0)
}
