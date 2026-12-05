import KramaCore
@testable import KramaRender
import Metal
import Testing

@MainActor @Test func mixNodeBlendModesOpacitySoloAndCrossfade() throws {
    let context = try RenderContext()
    let mix = try MixNode(id: NodeID(), context: context, layerCount: 2, width: 16, height: 16)

    func solid(_ b: UInt8, _ g: UInt8, _ r: UInt8) throws -> MTLTexture {
        let t = try context.makeTarget(width: 4, height: 4)
        let px: [UInt8] = [b, g, r, 255]
        t.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0,
                  withBytes: (0..<16).flatMap { _ in px }, bytesPerRow: 16)
        return t
    }
    func readCenter() throws -> [UInt8] {
        guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
        mix.render(cb)
        cb.commit()
        cb.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: 4)
        try #require(mix.outputTexture).getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(8, 8, 1, 1), mipmapLevel: 0)
        return px
    }

    let dimRed = try solid(0, 0, 120)
    let dimBlue = try solid(120, 0, 0)
    let green = try solid(0, 255, 0)
    mix.setInputs(["layer1": dimRed, "layer2": dimBlue, "preview": green])

    // Add blend: dimRed + dimBlue -> blue ~120, red ~120.
    mix.setParam("layer2_blend", .string("Add"))
    let added = try readCenter()
    #expect((110...130).contains(added[0]) && (110...130).contains(added[2]), "add blend: \(added)")

    // Solo layer 1 isolates dimRed even while layer 2 is wired.
    mix.setParam("layer1_solo", .bool(true))
    let soloed = try readCenter()
    #expect(soloed[0] < 5 && (110...130).contains(soloed[2]), "solo layer1: \(soloed)")
    mix.setParam("layer1_solo", .bool(false))

    // Crossfade = 1.0 cuts cleanly from Program mix to Preview bus (green).
    mix.setParam("crossfade", .float(1.0))
    let previewed = try readCenter()
    #expect(previewed[1] > 245 && previewed[2] < 5, "crossfade to preview: \(previewed)")
}

@MainActor @Test func clipNodeRetriggerDeactivateAndParams() throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let shaderURL = build.appendingPathComponent("test-clip-shader.metal")
    try "float4 krama(float2 uv, KramaInfo k) { return float4(0.0, 1.0, 0.25, 1.0); }\n"
        .write(to: shaderURL, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let clip = try ClipNode(id: NodeID(), url: shaderURL, context: context)
    defer { clip.stop() }
    clip.setPixelSize(width: 8, height: 8)

    func pixel() throws -> [UInt8] {
        guard let cb = context.queue.makeCommandBuffer() else { throw RenderError(description: "no cb") }
        clip.render(cb)
        cb.commit()
        cb.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: 4)
        try #require(clip.outputTexture).getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return px
    }

    clip.retrigger(currentBeat: 0)
    let onPx = try pixel()
    #expect(onPx[1] > 250, "active shader clip: \(onPx)")

    clip.deactivate()
    let offPx = try pixel()
    #expect(offPx[0] < 5 && offPx[1] < 5 && offPx[2] < 5, "deactivated clip clears to black: \(offPx)")

    clip.setParam("quantize", .string("2 Beats"))
    clip.setParam("autopilot", .string("Random"))
    clip.setParam("beat_sync", .bool(true))
    clip.setParam("beats", .float(16))
    #expect(clip.paramValue("quantize") == .string("2 Beats"))
    #expect(clip.paramValue("autopilot") == .string("Random"))
    #expect(clip.paramValue("beat_sync") == .bool(true))
    #expect(clip.paramValue("beats") == .float(16))
}
