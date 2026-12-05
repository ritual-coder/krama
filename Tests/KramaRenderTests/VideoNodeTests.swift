import AVFoundation
import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

/// Write a one-second 320x240 clip of solid green, so the test needs no video file from
/// outside the repo.
func makeGreenClip(at url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
    ])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? RenderError(description: "writer did not start") }
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<30 {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        guard let buffer else { throw RenderError(description: "no pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<240 {
            for x in 0..<320 {
                let p = base + y * rowBytes + x * 4
                p[0] = 0; p[1] = 200; p[2] = 0; p[3] = 255  // B, G, R, A
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)) else {
            throw writer.error ?? RenderError(description: "append failed")
        }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { throw writer.error ?? RenderError(description: "clip was not written") }
}

@MainActor @Test func videoFramesArriveAsIOSurfaceTextures() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let clip = build.appendingPathComponent("test-clip.mov")
    try makeGreenClip(at: clip)

    let context = try RenderContext()
    let node = try VideoNode(id: NodeID(), url: clip, context: context, muted: true)
    #expect(node.outputTexture == nil)  // nothing decoded yet

    // The player becomes ready through work it posts to the main queue, so the test must
    // give the main actor back while it waits (spinning the run loop here does not).
    // Up to 30 s: alone the first frame comes in about 0.5 s, but in the full run the main
    // actor is shared with the other render tests and loading took about 9.8 s (the 8 s
    // limit this had failed one full run in two, with the item never loaded).
    let deadline = Date().addingTimeInterval(30)
    while !node.needsRender, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(node.needsRender, "no frame after 30 s: \(node.statusDescription)")
    let commandBuffer = try #require(context.queue.makeCommandBuffer())
    node.render(commandBuffer)
    commandBuffer.commit()
    #expect(!node.needsRender)  // that frame is now shown; no new one in the same instant

    let texture = try #require(node.outputTexture)
    #expect(texture.width == 320 && texture.height == 240)
    #expect(texture.iosurface != nil)  // backed by the decoder's own surface: not a copy
    var pixel = [UInt8](repeating: 0, count: 4)
    texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(160, 120, 1, 1), mipmapLevel: 0)
    // Green, allowing for H.264's colour conversion.
    #expect(pixel[1] > 150 && pixel[0] < 60 && pixel[2] < 60)
}
