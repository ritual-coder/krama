import AppKit
import CoreGraphics
import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

/// Writes a 100x100 PNG whose left half is pure red and right half is pure blue.
private func makeSplitColorPNG(at url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let w = 100, h = 100
    let cs = CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info) else {
        throw RenderError(description: "failed to allocate test bitmap")
    }
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 50, height: 100))
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 50, y: 0, width: 50, height: 100))
    guard let cg = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw RenderError(description: "failed to create png destination")
    }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw RenderError(description: "failed to finalize png")
    }
}

@MainActor @Test func imageNodeCropResizeAndPanZoom() throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    let png = build.appendingPathComponent("test-split.png")
    try makeSplitColorPNG(at: png)

    let context = try RenderContext()
    let node = try ImageNode(id: NodeID(), url: png, context: context)
    #expect(node.outputTexture?.width == 100)
    #expect(node.outputTexture?.height == 100)

    // Crop out the left red half -> output shrinks to 50x100 and samples blue.
    node.setParam("crop_left", .float(0.5))
    #expect(node.needsRender)
    let cb1 = try #require(context.queue.makeCommandBuffer())
    node.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()

    let croppedTex = try #require(node.outputTexture)
    #expect(croppedTex.width == 50 && croppedTex.height == 100)
    var px = [UInt8](repeating: 0, count: 4)  // BGRA
    croppedTex.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(25, 50, 1, 1), mipmapLevel: 0)
    #expect(px[0] > 200 && px[2] < 30)  // blue side

    // Resize width with lock_aspect on: 50x100 -> 120x240.
    node.setParam("width", .float(120))
    #expect(node.paramValue("height") == .float(240))
    let cb2 = try #require(context.queue.makeCommandBuffer())
    node.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    #expect(node.outputTexture?.width == 120 && node.outputTexture?.height == 240)

    // Pan/zoom reset returns cleanly to source 100x100.
    node.setParam("crop_left", .float(0))
    node.setParam("width", .float(100))
    node.setParam("zoom", .float(0.5))
    node.setParam("pan_x", .float(0.8))
    let cb3 = try #require(context.queue.makeCommandBuffer())
    node.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    #expect(node.outputTexture?.width == 100 && node.outputTexture?.height == 100)
    // Top-left corner at zoom 0.5 + pan should fall outside source bounds -> padded black.
    node.outputTexture?.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(2, 2, 1, 1), mipmapLevel: 0)
    #expect(px[0] < 10 && px[1] < 10 && px[2] < 10)
}

@MainActor
private func syncRender(_ node: CanvasNode, queue: MTLCommandQueue) throws {
    let cb = try #require(queue.makeCommandBuffer())
    node.render(cb)
    cb.commit()
    cb.waitUntilCompleted()
}

@MainActor @Test func videoNodeTrimStartEndAndCrop() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let clip = build.appendingPathComponent("test-clip-edit.mov")
    try makeGreenClip(at: clip)  // 1.0 second 320x240 clip

    let context = try RenderContext()
    let node = try VideoNode(id: NodeID(), url: clip, context: context, muted: true)

    let deadline = Date().addingTimeInterval(30)
    while (!node.needsRender || node.durationSeconds == nil) && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(node.durationSeconds != nil)

    // Define start_sec = 0.25 and end_sec = 0.75 on a 1.0s clip -> 0.5s trimmed segment & synced fractions.
    node.setParam("start_sec", .float(0.25))
    node.setParam("end_sec", .float(0.75))
    let trimmedDur = try #require(node.trimmedDurationSeconds)
    #expect(abs(trimmedDur - 0.5) < 0.05)
    if case .float(let ts)? = node.paramValue("trim_start") {
        #expect(abs(ts - 0.25) < 0.05)
    } else {
        Issue.record("missing trim_start readout")
    }

    // Crop right half off -> renders cropped 160x240 Metal texture.
    node.setParam("crop_right", .float(0.5))
    #expect(node.needsRender)
    try syncRender(node, queue: context.queue)

    let out = try #require(node.outputTexture)
    #expect(out.width == 160 && out.height == 240)
}
