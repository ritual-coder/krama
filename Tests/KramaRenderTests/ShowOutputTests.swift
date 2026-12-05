import AVFoundation
import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

private func bgra(_ t: MTLTexture, _ x: Int, _ y: Int) -> [Int] {
    var p = [UInt8](repeating: 0, count: 4)
    t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return p.map(Int.init)
}

@MainActor @Test func outputNodeRendersPassThroughBlackoutAndTestPattern() throws {
    let context = try RenderContext()
    let output = OutputNode(id: NodeID(), target: "window", context: context, headless: true)

    let displays = [
        DisplayInfo(index: 1, screenID: 1, name: "Built-in", width: 2560, height: 1600, scale: 2, isMain: true),
        DisplayInfo(index: 2, screenID: 2, name: "LG UltraFine", width: 3840, height: 2160, scale: 2, isMain: false),
    ]
    #expect(OutputNode.resolveDisplay("2", in: displays)?.name == "LG UltraFine")
    #expect(OutputNode.resolveDisplay("ultrafine", in: displays)?.index == 2)

    // 1. SMPTE-style test pattern renders non-black color bars without an upstream wire.
    output.setParam("test_pattern", .bool(true))
    let cb1 = try #require(context.queue.makeCommandBuffer())
    output.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let patternTex = try #require(output.outputTexture)
    #expect(patternTex.width == 1280 && patternTex.height == 720)
    let firstBar = bgra(patternTex, 60, 100)
    #expect(firstBar[0] > 100 && firstBar[1] > 100 && firstBar[2] > 100)

    // 2. Live pass-through forwards an upstream red texture.
    output.setParam("test_pattern", .bool(false))
    let src = try context.makeTarget(width: 8, height: 8)
    var redBytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
    for i in stride(from: 0, to: redBytes.count, by: 4) {
        redBytes[i] = 0; redBytes[i + 1] = 0; redBytes[i + 2] = 255; redBytes[i + 3] = 255
    }
    src.replace(region: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0, withBytes: &redBytes, bytesPerRow: 32)
    output.setInputs(["in": src])

    let cb2 = try #require(context.queue.makeCommandBuffer())
    output.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    let passTex = try #require(output.outputTexture)
    #expect(passTex.width == 8 && bgra(passTex, 4, 4) == [0, 0, 255, 255])

    // 3. Blackout immediately overrides output to black.
    output.setParam("blackout", .bool(true))
    let cb3 = try #require(context.queue.makeCommandBuffer())
    output.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    let blackTex = try #require(output.outputTexture)
    #expect(bgra(blackTex, 0, 0) == [0, 0, 0, 255])

    // 4. Closing the external Output window syncs enabled=false so re-enabling/show opens it again.
    var closeNotified = false
    output.onWindowClosed = { closeNotified = true }
    output.handleWindowClosed()
    #expect(closeNotified)
    #expect(output.paramValue("enabled") == .bool(false))
    #expect(output.statusBadge == "output paused")
    output.setParam("enabled", .bool(true))
    #expect(output.paramValue("enabled") == .bool(true))
    output.stop()
}

@MainActor @Test func videoRecorderWritesPlayableMovieFromMetalTextures() async throws {
    let context = try RenderContext()
    let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("krama-rec-\(UUID().uuidString.prefix(8)).mp4")
    defer { try? FileManager.default.removeItem(at: outURL) }

    let w = 64, h = 64
    let recorder = try VideoRecorder(url: outURL, width: w, height: h, codec: .h264, targetNodeName: "test", context: context)
    let tex = try context.makeTarget(width: w, height: h)

    @MainActor func encodeFrame(_ frame: Int) throws {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let green = UInt8(min(255, frame * 32))
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = 40
            bytes[i + 1] = green
            bytes[i + 2] = 220
            bytes[i + 3] = 255
        }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: w * 4)

        let cb = try #require(context.queue.makeCommandBuffer())
        recorder.append(texture: tex, timestamp: Double(frame) / 30.0, on: cb)
        cb.commit()
        cb.waitUntilCompleted()
    }

    for frame in 0..<8 {
        try encodeFrame(frame)
    }

    let summary = try await recorder.stop()
    #expect(summary.frames >= 1)
    #expect(summary.width == w && summary.height == h)
    #expect(FileManager.default.fileExists(atPath: outURL.path))

    let asset = AVURLAsset(url: outURL)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    #expect(tracks.count == 1)
    let naturalSize = try await tracks[0].load(.naturalSize)
    #expect(Int(naturalSize.width) == w && Int(naturalSize.height) == h)
}
