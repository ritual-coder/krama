import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

private func px(_ t: MTLTexture, _ x: Int, _ y: Int) -> [Int] {
    var p = [UInt8](repeating: 0, count: 4)
    t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return p.map(Int.init)
}

@MainActor @Test func iosurfaceBrokerZeroCopyRoundTrip() throws {
    let context = try RenderContext()
    let broker = IOSurfaceBroker(device: context.device)
    let shared = try #require(broker.makeSurface(width: 4, height: 4))

    // BGRA: red top-left pixel, blue bottom-right pixel.
    var bytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
    bytes[0] = 0; bytes[1] = 0; bytes[2] = 255; bytes[3] = 255
    let last = (3 * 4 + 3) * 4
    bytes[last] = 255; bytes[last + 1] = 0; bytes[last + 2] = 0; bytes[last + 3] = 255
    shared.texture.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 16)

    let imported = try #require(broker.lookupTexture(surfaceID: shared.surfaceID))
    #expect(imported.width == 4 && imported.height == 4)
    #expect(px(imported, 0, 0) == [0, 0, 255, 255])
    #expect(px(imported, 3, 3) == [255, 0, 0, 255])
}

@MainActor @Test func syphonOutInRoundTripPreservesOrientation() throws {
    let context = try RenderContext()
    let serverName = "KramaTest-\(UUID().uuidString.prefix(8))"

    // 4x4 Metal texture: top half (y=0,1) solid RED, bottom half (y=2,3) solid BLUE.
    let source = try context.makeTarget(width: 4, height: 4)
    var bytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
    for y in 0..<4 {
        for x in 0..<4 {
            let idx = (y * 4 + x) * 4
            if y < 2 {
                bytes[idx] = 0; bytes[idx + 1] = 0; bytes[idx + 2] = 255; bytes[idx + 3] = 255
            } else {
                bytes[idx] = 255; bytes[idx + 1] = 0; bytes[idx + 2] = 0; bytes[idx + 3] = 255
            }
        }
    }
    source.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 16)

    let outNode = SyphonOutNode(id: NodeID(), serverName: serverName, context: context)
    outNode.setInputs(["in": source])
    let cb1 = try #require(context.queue.makeCommandBuffer())
    outNode.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()

    #expect(SyphonDirectory.servers().contains(where: { $0.name == serverName }))

    let inNode = SyphonInNode(id: NodeID(), serverName: serverName, context: context)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    inNode.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()

    let received = try #require(inNode.outputTexture)
    #expect(received.width == 4 && received.height == 4)
    let top = px(received, 1, 0)
    let bottom = px(received, 1, 3)
    #expect(top[2] > 200 && top[0] < 40)
    #expect(bottom[0] > 200 && bottom[2] < 40)
}

@MainActor @Test func liveAppNodeCropChromaKeyAndMinimizedBadge() throws {
    let context = try RenderContext()
    // 8x8 green screen frame with a 2x2 red block in the center (x=3..4, y=3..4) and blue corner at (2,2).
    let src = try context.makeTarget(width: 8, height: 8)
    var bytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
    for y in 0..<8 {
        for x in 0..<8 {
            let i = (y * 8 + x) * 4
            if (3...4).contains(x) && (3...4).contains(y) {
                bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 255; bytes[i + 3] = 255  // red center
            } else {
                bytes[i] = 0; bytes[i + 1] = 255; bytes[i + 2] = 0; bytes[i + 3] = 255  // green screen
            }
        }
    }
    src.replace(region: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 32)

    let appNode = LiveAppNode(id: NodeID(), target: "nonexistent-window-query", context: context)
    appNode.setSyntheticSource(src)
    appNode.setParam("crop_x", .float(0.25))
    appNode.setParam("crop_y", .float(0.25))
    appNode.setParam("crop_w", .float(0.5))
    appNode.setParam("crop_h", .float(0.5))
    appNode.setParam("key_enable", .bool(true))
    appNode.setParam("key_color", .string("#00FF00"))
    appNode.setParam("key_tolerance", .float(0.2))
    appNode.setParam("key_softness", .float(0.05))

    let cb = try #require(context.queue.makeCommandBuffer())
    appNode.render(cb)
    cb.commit()
    cb.waitUntilCompleted()

    let out = try #require(appNode.outputTexture)
    #expect(out.width == 4 && out.height == 4)
    let center = px(out, 2, 2)
    let edge = px(out, 0, 0)
    #expect(center[2] > 180 && center[3] > 200)
    #expect(edge[3] < 40)

    appNode.setWindowMinimized(true)
    #expect(appNode.statusBadge == "paused: window minimized")
    #expect(appNode.outputTexture != nil)
}

@MainActor @Test func ndiRuntimeAndLoopbackRoundTrip() throws {
    let context = try RenderContext()
    let streamName = "StageTest-\(UUID().uuidString.prefix(8))"

    if !NDIRuntime.shared.isNativeLoaded {
        #expect(NDIRuntime.shared.statusMessage.contains("ndi.video"))
    }

    let src = try context.makeTarget(width: 4, height: 4)
    var bytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
    for idx in stride(from: 0, to: bytes.count, by: 4) {
        bytes[idx] = 255; bytes[idx + 1] = 0; bytes[idx + 2] = 255; bytes[idx + 3] = 255  // magenta
    }
    src.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 16)

    let outNode = NDIOutNode(id: NodeID(), streamName: streamName, context: context)
    outNode.setInputs(["in": src])
    let cb1 = try #require(context.queue.makeCommandBuffer())
    outNode.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()

    #expect(NDIRuntime.shared.availableSources().contains(streamName))

    let inNode = NDIInNode(id: NodeID(), sourceName: streamName, context: context)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    inNode.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()

    let rx = try #require(inNode.outputTexture)
    let p = px(rx, 2, 2)
    #expect(p[0] > 200 && p[1] < 40 && p[2] > 200 && p[3] > 200)
    #expect(inNode.statusBadge == nil)
}
