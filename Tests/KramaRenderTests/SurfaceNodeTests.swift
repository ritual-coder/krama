import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

@MainActor
private func makeSolidTexture(context: RenderContext, rgba: (UInt8, UInt8, UInt8, UInt8), width: Int = 64, height: Int = 64) throws -> MTLTexture {
    let tex = try context.makeTarget(width: width, height: height)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        bytes[i] = rgba.2      // B
        bytes[i + 1] = rgba.1  // G
        bytes[i + 2] = rgba.0  // R
        bytes[i + 3] = rgba.3  // A
    }
    tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
    return tex
}

@MainActor
private func syncRenderSurface(_ surface: SurfaceNode, queue: MTLCommandQueue) throws -> MTLTexture {
    let cb = try #require(queue.makeCommandBuffer())
    surface.render(cb)
    cb.commit()
    cb.waitUntilCompleted()
    return try #require(surface.outputTexture)
}

@MainActor
private func readPixelBGRA(_ tex: MTLTexture, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    var px = [UInt8](repeating: 0, count: 4)
    tex.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return (px[2], px[1], px[0], px[3])
}

@MainActor @Test func surfaceNodeRendersQuadWarpSoftEdgeBezierMaskAndLiveSlices() throws {
    let context = try RenderContext()
    let surface = try SurfaceNode(id: NodeID(), context: context, aspect: .native, width: 200, height: 100)

    let redTex = try makeSolidTexture(context: context, rgba: (255, 0, 0, 255))
    let blueTex = try makeSolidTexture(context: context, rgba: (0, 0, 255, 255))

    // Slice 1 (Group 1) mapped to left half, Slice 2 (Group 2) mapped to right half via dedicated slice2 input.
    surface.setParam("slices", .float(2))
    surface.setParam("active_slice", .float(1))
    surface.setParam("tl_x", .float(0)); surface.setParam("tl_y", .float(0))
    surface.setParam("tr_x", .float(0.5)); surface.setParam("tr_y", .float(0))
    surface.setParam("br_x", .float(0.5)); surface.setParam("br_y", .float(1))
    surface.setParam("bl_x", .float(0)); surface.setParam("bl_y", .float(1))

    surface.setParam("active_slice", .float(2))
    surface.setParam("slice_group", .float(2))
    surface.setParam("tl_x", .float(0.5)); surface.setParam("tl_y", .float(0))
    surface.setParam("tr_x", .float(1)); surface.setParam("tr_y", .float(0))
    surface.setParam("br_x", .float(1)); surface.setParam("br_y", .float(1))
    surface.setParam("bl_x", .float(0.5)); surface.setParam("bl_y", .float(1))

    surface.setInputs(["in": redTex, "slice2": blueTex])
    let out1 = try syncRenderSurface(surface, queue: context.queue)
    #expect(out1.width == 200 && out1.height == 100)

    let leftPx = readPixelBGRA(out1, x: 50, y: 50)
    let rightPx = readPixelBGRA(out1, x: 150, y: 50)
    #expect(leftPx.r > 200 && leftPx.b < 30)
    #expect(rightPx.b > 200 && rightPx.r < 30)

    // Save mapping preset, drop Group 2 fader to 0 -> right half fades to black.
    var st = surface.state
    st.savePreset(named: "DualSplit")
    surface.state = st
    surface.setParam("group2_opacity", .float(0))
    let out2 = try syncRenderSurface(surface, queue: context.queue)
    let fadedRight = readPixelBGRA(out2, x: 150, y: 50)
    #expect(fadedRight.b < 10 && fadedRight.r < 10)

    // Trigger saved preset restores Group 2 opacity and switches aspect to 1:1.
    surface.setParam("preset", .string("DualSplit"))
    surface.setParam("aspect", .string("1:1"))
    surface.setParam("mask_enabled", .bool(true))
    let out3 = try syncRenderSurface(surface, queue: context.queue)
    #expect(out3.width == 100 && out3.height == 100)

    // Outside corner is masked out by the Bezier mask while center of left slice stays red.
    let maskedCorner = readPixelBGRA(out3, x: 2, y: 2)
    let insideRed = readPixelBGRA(out3, x: 30, y: 50)
    #expect(maskedCorner.r < 15 && maskedCorner.b < 15)
    #expect(insideRed.r > 200)
}
