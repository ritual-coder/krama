import CoreGraphics
import Metal
import Testing
@testable import KramaRender

/// (b, g, r, a) at x, y.
private func px(_ t: MTLTexture, _ x: Int, _ y: Int) -> [Int] {
    var p = [UInt8](repeating: 0, count: 4)
    t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return p.map(Int.init)
}

@MainActor private func draw(_ placements: [Placement], _ context: RenderContext, size: Int = 8) throws -> MTLTexture {
    let canvas = try context.makeTarget(width: size, height: size)
    let cb = try #require(context.queue.makeCommandBuffer())
    try Compositor(context: context).draw(placements, into: canvas, clear: MTLClearColor(red: 0, green: 0, blue: 1, alpha: 1), commandBuffer: cb)
    cb.commit(); cb.waitUntilCompleted()
    return canvas
}

@MainActor @Test func orientationColourAndClipping() throws {
    let context = try RenderContext()
    // A 2x1 picture: red on the left, green on the right.
    let picture = try context.makeTarget(width: 2, height: 1)
    var bytes: [UInt8] = [0, 0, 255, 255, 0, 255, 0, 255]  // BGRA, BGRA
    picture.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 8)
    func red(_ p: [Int]) -> Bool { p[2] > 200 && p[1] < 60 }
    func green(_ p: [Int]) -> Bool { p[1] > 200 && p[2] < 60 }

    var p = Placement(texture: picture)
    var c = try draw([p], context)
    #expect(red(px(c, 1, 4)) && green(px(c, 6, 4)))           // as is: red left, green right

    p.mirror = true
    c = try draw([p], context)
    #expect(green(px(c, 1, 4)) && red(px(c, 6, 4)))           // mirrored

    p.mirror = false; p.quarterTurns = 1
    c = try draw([p], context)
    #expect(red(px(c, 4, 1)) && green(px(c, 4, 6)))           // a clockwise turn puts the left side on top

    p.quarterTurns = 0; p.adjust.saturation = 0
    c = try draw([p], context)
    let grey = px(c, 1, 4)
    #expect(abs(grey[0] - grey[1]) < 4 && abs(grey[1] - grey[2]) < 4 && grey[2] > 20)  // red becomes grey

    p.adjust = ColorAdjust(); p.adjust.invert = true
    c = try draw([p], context)
    #expect(px(c, 1, 4)[2] < 60 && px(c, 1, 4)[1] > 200)      // inverted red is cyan

    p.adjust = ColorAdjust(); p.adjust.tint = SIMD3(0, 1, 1)
    c = try draw([p], context)
    #expect(px(c, 1, 4)[2] < 30)                              // a cyan tint removes the red

    p.adjust = ColorAdjust(); p.clip = CGRect(x: 0, y: 0, width: 0.5, height: 1)
    c = try draw([p], context)
    #expect(red(px(c, 1, 4)) && px(c, 6, 4) == [255, 0, 0, 255])  // right half untouched: still the blue clear colour
}
