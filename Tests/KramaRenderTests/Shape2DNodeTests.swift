import Foundation
import KramaCore
import KramaRender
import Metal
import Testing

@MainActor
@Test func shape2DNodeRendersAllSixSDFShapesWithOutlineInvertTransparencyAndDynamicSpecs() throws {
    let context = try RenderContext()
    let node = Shape2DNode(id: NodeID(), context: context)

    func renderAndSample(_ normX: Double, _ normY: Double) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        let tex = try #require(node.outputTexture)
        let px = min(max(Int((normX * Double(tex.width)).rounded(.down)), 0), tex.width - 1)
        let py = min(max(Int((normY * Double(tex.height)).rounded(.down)), 0), tex.height - 1)
        var bytes = [UInt8](repeating: 0, count: 4)
        tex.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(px, py, 1, 1), mipmapLevel: 0)
        // RenderContext.pixelFormat is .bgra8Unorm
        return (r: bytes[2], g: bytes[1], b: bytes[0], a: bytes[3])
    }

    // 1. Default Circle: opaque white inside, transparent outside
    #expect(Set(node.paramSpecs.map(\.name)).contains("radius"))
    let cCenter = try renderAndSample(0.5, 0.5)
    let cCorner = try renderAndSample(0.05, 0.05)
    #expect(cCenter.r > 240 && cCenter.g > 240 && cCenter.b > 240 && cCenter.a > 240)
    #expect(cCorner.a == 0)

    // Invert flips mask: center transparent, corner white
    node.setParam("invert", .bool(true))
    let invCenter = try renderAndSample(0.5, 0.5)
    let invCorner = try renderAndSample(0.05, 0.05)
    #expect(invCenter.a == 0)
    #expect(invCorner.a > 240 && invCorner.r > 240)
    node.setParam("invert", .bool(false))

    // Outline makes center hollow while perimeter at x = 0.5 + 0.35 * 0.5 = 0.675 uses stroke_color
    node.setParam("outline", .bool(true))
    node.setParam("stroke", .float(0.04))
    node.setParam("stroke_color", .string("#FF0000FF"))
    let outCenter = try renderAndSample(0.5, 0.5)
    let outEdge = try renderAndSample(0.675, 0.5)
    #expect(outCenter.a == 0)
    #expect(outEdge.a > 200 && outEdge.r > 200 && outEdge.g < 20 && outEdge.b < 20)
    node.setParam("outline", .bool(false))

    // 3D rotation (rx, ry, rz): rx = 70 foreshortens circle vertically while preserving horizontal radius
    let sharedSpecs = Set(node.paramSpecs.map(\.name))
    #expect(sharedSpecs.contains("rx") && sharedSpecs.contains("ry") && sharedSpecs.contains("rz") && sharedSpecs.contains("stroke_color"))
    node.setParam("rx", .float(70.0))
    let tiltedTop = try renderAndSample(0.5, 0.35)   // outside foreshortened Y extent (0.35 * cos(70°) ≈ 0.12)
    let tiltedSide = try renderAndSample(0.64, 0.5)  // still inside X radius
    #expect(tiltedTop.a == 0)
    #expect(tiltedSide.a > 200)
    node.setParam("rx", .float(0.0))

    // RGBA fill_color & bg_color compositing
    node.setParam("fill_color", .string("#FF000080"))
    node.setParam("bg_color", .string("#0000FF80"))
    let rgbaCenter = try renderAndSample(0.5, 0.5)
    let rgbaCorner = try renderAndSample(0.05, 0.05)
    // Corner is 50% blue premultiplied (b ≈ 128, a ≈ 128)
    #expect(rgbaCorner.a > 110 && rgbaCorner.a < 145 && rgbaCorner.b > 110 && rgbaCorner.r < 10)
    // Center composites 50% red over 50% blue -> alpha ≈ 0.75 (191), red ≈ 128, blue ≈ 64
    #expect(rgbaCenter.a > 175 && rgbaCenter.a < 205 && rgbaCenter.r > 110 && rgbaCenter.b > 50 && rgbaCenter.b < 80)
    node.setParam("fill_color", .string("#FFFFFF"))
    node.setParam("bg_color", .string("#00000000"))

    // 2. Rectangle with dynamic specs + custom fill & opaque bg
    node.setParam("shape", .string("Rectangle"))
    let rectSpecs = Set(node.paramSpecs.map(\.name))
    #expect(rectSpecs.contains("size_w") && rectSpecs.contains("size_h") && rectSpecs.contains("rect_corners"))
    #expect(!rectSpecs.contains("radius"))
    node.setParam("rect_corners", .float(0.08))
    let rectCenter = try renderAndSample(0.5, 0.5)
    #expect(rectCenter.a > 240)

    // 3. Polygon (hexagon)
    node.setParam("shape", .string("Polygon"))
    let polySpecs = Set(node.paramSpecs.map(\.name))
    #expect(polySpecs.contains("poly_sides") && polySpecs.contains("poly_radius") && polySpecs.contains("poly_corners"))
    node.setParam("poly_sides", .float(6))
    node.setParam("poly_corners", .float(0.03))
    let polyCenter = try renderAndSample(0.5, 0.5)
    let polyCorner = try renderAndSample(0.05, 0.05)
    #expect(polyCenter.a > 240)
    #expect(polyCorner.a == 0)

    // 4. Ring with open arc_angle = 180 deg (right side lit at 3 o'clock, left side empty at 9 o'clock)
    node.setParam("shape", .string("Ring"))
    let ringSpecs = Set(node.paramSpecs.map(\.name))
    #expect(ringSpecs.contains("ring_radius") && ringSpecs.contains("ring_thickness") && ringSpecs.contains("arc_angle"))
    node.setParam("ring_radius", .float(0.35))
    node.setParam("ring_thickness", .float(0.08))
    node.setParam("arc_angle", .float(180.0))
    let ringRight = try renderAndSample(0.675, 0.5)
    let ringLeft = try renderAndSample(0.325, 0.5)
    let ringCenter = try renderAndSample(0.5, 0.5)
    #expect(ringRight.a > 200)
    #expect(ringLeft.a == 0)
    #expect(ringCenter.a == 0)

    // 5. Line with Round and Square caps
    node.setParam("shape", .string("Line"))
    let lineSpecs = Set(node.paramSpecs.map(\.name))
    #expect(lineSpecs.contains("point_a_x") && lineSpecs.contains("point_b_x") && lineSpecs.contains("line_thickness") && lineSpecs.contains("cap"))
    node.setParam("cap", .string("Round"))
    let lineMid = try renderAndSample(0.5, 0.5)
    let lineOff = try renderAndSample(0.5, 0.2)
    #expect(lineMid.a > 240)
    #expect(lineOff.a == 0)
    node.setParam("cap", .string("Square"))
    let lineSqMid = try renderAndSample(0.5, 0.5)
    #expect(lineSqMid.a > 240)

    // 6. Star
    node.setParam("shape", .string("Star"))
    let starSpecs = Set(node.paramSpecs.map(\.name))
    #expect(starSpecs.contains("star_points") && starSpecs.contains("star_outer_radius") && starSpecs.contains("star_inner_radius"))
    let starCenter = try renderAndSample(0.5, 0.5)
    let starCorner = try renderAndSample(0.05, 0.05)
    #expect(starCenter.a > 240)
    #expect(starCorner.a == 0)

    // Patchbay category & Pipe parsing integration
    #expect(Theme.PatchbayNodeCategory.category(forKind: "shape2d") == .texture)
    #expect(Theme.PatchbayNodeCategory.texture.menuKinds.contains("shape2d"))
    let plan = try PipeParser.parse("shape2d:star |> output:")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[0].kind == .shape2d)
}

@MainActor
@Test func rgbaColorHexParsingAndRampAlphaStopsWorkEndToEnd() throws {
    let opaque = try #require(RGBColor(hex: "#336699"))
    #expect(opaque.a == 1.0)
    #expect(opaque.hex == "#336699")
    #expect(opaque.hexRGBA == "#336699FF")

    let translucent = try #require(RGBColor(hex: "#FF800080"))
    #expect(abs(translucent.r - 1.0) < 0.01)
    #expect(abs(translucent.a - (128.0 / 255.0)) < 0.01)
    #expect(translucent.hex == "#FF800080")
    #expect(translucent.hexRGBA == "#FF800080")

    let mixed = translucent.mixed(with: opaque, 0.5)
    #expect(abs(mixed.a - 0.75) < 0.02)

    // RampNode preserves stop alpha through parse/format and GPU render
    let context = try RenderContext()
    let ramp = RampNode(id: NodeID(), context: context)
    ramp.setParam("stops", .string("0:#FF000000,1:#00FF00FF"))
    let cmd = try #require(context.queue.makeCommandBuffer())
    ramp.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()
    let tex = try #require(ramp.outputTexture)
    var left = [UInt8](repeating: 0, count: 4)
    var right = [UInt8](repeating: 0, count: 4)
    tex.getBytes(&left, bytesPerRow: 4, from: MTLRegionMake2D(0, tex.height / 2, 1, 1), mipmapLevel: 0)
    tex.getBytes(&right, bytesPerRow: 4, from: MTLRegionMake2D(tex.width - 1, tex.height / 2, 1, 1), mipmapLevel: 0)
    #expect(left[3] < 10)
    #expect(right[3] > 245 && right[1] > 245)
}
