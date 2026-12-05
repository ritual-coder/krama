import Foundation
import KramaCore
import KramaRender
import Metal
import Testing

@MainActor
@Test func colorMaskAndBlendNodesRenderRGBAAndHDRModesCorrectly() throws {
    let context = try RenderContext()

    func render(_ node: CanvasNode) throws -> MTLTexture {
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        return try #require(node.outputTexture)
    }

    func sampleBGRA8(_ tex: MTLTexture, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var b = [UInt8](repeating: 0, count: 4)
        tex.getBytes(&b, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return (r: b[2], g: b[1], b: b[0], a: b[3])
    }

    func sampleRGBA16F(_ tex: MTLTexture, x: Int, y: Int) -> (r: Float, g: Float, b: Float, a: Float) {
        var h = [Float16](repeating: 0, count: 4)
        tex.getBytes(&h, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return (r: Float(h[0]), g: Float(h[1]), b: Float(h[2]), a: Float(h[3]))
    }

    // 1. ColorNode generates premultiplied solid RGBA texture
    let redColor = ColorNode(id: NodeID(), context: context)
    redColor.setParam("color", .string("#FF000080"))
    let redTex = try render(redColor)
    let rPx = sampleBGRA8(redTex, x: 10, y: 10)
    #expect(rPx.r > 120 && rPx.r < 138 && rPx.g == 0 && rPx.b == 0 && rPx.a > 120 && rPx.a < 138)

    let solidRed = ColorNode(id: NodeID(), context: context)
    solidRed.setParam("color", .string("#CC0000FF"))
    let solidRedTex = try render(solidRed)

    let solidGreen = ColorNode(id: NodeID(), context: context)
    solidGreen.setParam("color", .string("#00CC00FF"))
    let solidGreenTex = try render(solidGreen)

    let midGray = ColorNode(id: NodeID(), context: context)
    midGray.setParam("color", .string("#808080FF"))
    let midGrayTex = try render(midGray)

    // 2. MaskNode: luminance mask, invert, low/high clip, optional background, premultiply
    let maskNode = MaskNode(id: NodeID(), context: context)
    maskNode.setInputs(["source": solidRedTex, "mask": midGrayTex])
    maskNode.setParam("premultiply", .bool(true))
    let maskedTex = try render(maskNode)
    let mPx = sampleBGRA8(maskedTex, x: 10, y: 10)
    // 50% gray mask -> alpha ≈ 128, premultiplied red ≈ 0.8 * 0.5 * 255 ≈ 102
    #expect(mPx.a > 115 && mPx.a < 140)
    #expect(mPx.r > 90 && mPx.r < 115)

    // Low clip above 0.6 crushes 0.5 gray matte to 0 (fully transparent)
    maskNode.setParam("low_clip", .float(0.6))
    maskNode.setParam("high_clip", .float(0.9))
    let crushedTex = try render(maskNode)
    #expect(sampleBGRA8(crushedTex, x: 10, y: 10).a == 0)

    // Invert flips crushed 0 -> 1 (fully opaque red)
    maskNode.setParam("invert", .bool(true))
    let invertedTex = try render(maskNode)
    #expect(sampleBGRA8(invertedTex, x: 10, y: 10).a > 245)

    // Optional background fills masked-out areas when connected
    maskNode.setParam("invert", .bool(false))
    maskNode.setInputs(["source": solidRedTex, "mask": midGrayTex, "background": solidGreenTex])
    let withBgTex = try render(maskNode)
    let bgPx = sampleBGRA8(withBgTex, x: 10, y: 10)
    #expect(bgPx.g > 190 && bgPx.r < 10 && bgPx.a > 245)

    // 3. BlendNode: all 14 modes, unclamped HDR Add in rgba16Float, clamp_output, swap_inputs, preserve_alpha
    #expect(BlendMode.allCases.count == 14)
    let blendNode = BlendNode(id: NodeID(), context: context)
    blendNode.setInputs(["base": solidRedTex, "blend": solidRedTex])
    blendNode.setParam("mode", .string("Add"))
    blendNode.setParam("clamp_output", .bool(false))
    let hdrTex = try render(blendNode)
    let hdrPx = sampleRGBA16F(hdrTex, x: 10, y: 10)
    // 0.8 + 0.8 = 1.6 HDR!
    #expect(hdrPx.r > 1.5 && hdrPx.r < 1.7)

    blendNode.setParam("clamp_output", .bool(true))
    let clampedTex = try render(blendNode)
    let clampedPx = sampleRGBA16F(clampedTex, x: 10, y: 10)
    #expect(clampedPx.r <= 1.001 && clampedPx.r > 0.99)

    // Swap inputs with Normal mode flips visible layer
    blendNode.setInputs(["base": solidRedTex, "blend": solidGreenTex])
    blendNode.setParam("mode", .string("Normal"))
    blendNode.setParam("swap_inputs", .bool(true))
    let swappedPx = sampleRGBA16F(try render(blendNode), x: 10, y: 10)
    #expect(swappedPx.r > 0.7 && swappedPx.g < 0.05)

    // Preserve alpha keeps base alpha (0.5 from redColor) even when blending opaque green
    blendNode.setInputs(["base": redTex, "blend": solidGreenTex])
    blendNode.setParam("swap_inputs", .bool(false))
    blendNode.setParam("preserve_alpha", .bool(true))
    let presPx = sampleRGBA16F(try render(blendNode), x: 10, y: 10)
    #expect(abs(presPx.a - 0.5) < 0.05)

    // Verify all 14 modes render cleanly on both BlendNode and MixNode
    let mixNode = try MixNode(id: NodeID(), context: context, layerCount: 2, width: 64, height: 64)
    mixNode.setInputs(["layer1": solidRedTex, "layer2": solidGreenTex])
    for mode in BlendMode.allCases {
        blendNode.setParam("mode", .string(mode.label))
        _ = try render(blendNode)
        mixNode.setParam("layer2_blend", .string(mode.label))
        _ = try render(mixNode)
    }

    // Categories & Pipe integration
    #expect(Theme.PatchbayNodeCategory.category(forKind: "color") == .texture)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "mask") == .texture)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "blend") == .composite)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "value") == .control)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "random") == .control)
    let pipe = try PipeParser.parse("color:#FF0000FF |> mask: |> blend:screen |> output:")
    #expect(pipe.stages.map(\.kind) == [.color, .mask, .blend, .output])
}

@Test func valueAndRandomControlNodesEvaluateDeterministicallyWithTypesBoundsSmoothAndQuantize() throws {
    var graph = Graph()
    let engine = SignalNodeEngine()

    // 1. Value node: Float with custom min/max updates dynamic ParamSpec bounds
    let valPorts = SignalNodeEngine.defaultPorts(for: "value")
    var valParams = SignalNodeEngine.defaultParams(for: "value")
    valParams["min"] = .float(-10)
    valParams["max"] = .float(50)
    valParams["value"] = .float(25)
    let valID = try graph.add(NodeRecord(name: "val1", kind: "value", inputs: valPorts.inputs, outputs: valPorts.outputs, params: valParams))

    let floatSpecs = engine.paramSpecs(for: "value", params: valParams)
    if case .number(let range)? = floatSpecs.first(where: { $0.name == "value" })?.kind {
        #expect(range == (-10.0)...50.0)
    } else {
        Issue.record("expected .number spec for Float value node")
    }

    // 2. Random node: deterministic seed, range, quantize, Gaussian, and smooth glide
    let rndPorts = SignalNodeEngine.defaultPorts(for: "random")
    var rndParams = SignalNodeEngine.defaultParams(for: "random")
    rndParams["min"] = .float(0)
    rndParams["max"] = .float(360)
    rndParams["seed"] = .float(42)
    rndParams["quantize"] = .float(15)
    rndParams["mode"] = .string("Clock")
    let rndID = try graph.add(NodeRecord(name: "rnd1", kind: "random", inputs: rndPorts.inputs, outputs: rndPorts.outputs, params: rndParams))

    let out1 = engine.evaluate(graph: graph.snapshot, time: 0.0, dt: 1.0 / 60.0, bpm: 120)
    #expect(out1[valID] == 25.0)
    let r0 = try #require(out1[rndID])
    #expect(r0 >= 0 && r0 <= 360)
    // Quantized to exact multiples of 15
    #expect(abs(r0.truncatingRemainder(dividingBy: 15)) < 1e-6)

    // Determinism: a fresh engine with the same seed & time produces the exact same number
    let engine2 = SignalNodeEngine()
    let outRepeat = engine2.evaluate(graph: graph.snapshot, time: 0.0, dt: 1.0 / 60.0, bpm: 120)
    #expect(outRepeat[rndID] == r0)

    // Next beat produces a new step, and smooth > 0 glides toward target instead of jumping instantaneously
    try graph.setParam(rndID, "smooth", .float(0.8))
    try graph.setParam(rndID, "quantize", .float(0.0))
    let stepped = engine.evaluate(graph: graph.snapshot, time: 0.5, dt: 1.0 / 60.0, bpm: 120)
    let rawNext = engine2.evaluate(graph: graph.snapshot, time: 0.5, dt: 0, bpm: 120)[rndID]!
    if abs(rawNext - r0) > 1.0 {
        let smoothedVal = try #require(stepped[rndID])
        #expect(abs(smoothedVal - rawNext) < abs(r0 - rawNext))
        #expect(abs(smoothedVal - rawNext) > 0.01)
    }

    // Vec3 & Color types populate spreads
    try graph.setParam(rndID, "type", .string("Vec3"))
    _ = engine.evaluate(graph: graph.snapshot, time: 1.0, dt: 1.0 / 60.0, bpm: 120)
    #expect(engine.spreads[rndID]?.count == 3)

    try graph.setParam(valID, "type", .string("Color"))
    try graph.setParam(valID, "value", .string("#FF800080"))
    _ = engine.evaluate(graph: graph.snapshot, time: 1.0, dt: 1.0 / 60.0, bpm: 120)
    #expect(engine.spreads[valID]?.count == 4)
    #expect(engine.dataPreviews[valID] == "#FF800080")
}
