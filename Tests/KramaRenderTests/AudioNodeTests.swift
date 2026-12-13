import AVFoundation
import Darwin
import Foundation
import KramaCore
import Metal
import os
import Testing
@testable import KramaRender

/// Write two seconds of a pure tone, so the test needs no audio file from outside the repo.
func makeTone(at url: URL, frequency: Double) throws {
    try? FileManager.default.removeItem(at: url)
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let frames = AVAudioFrameCount(88200)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let samples = buffer.floatChannelData![0]
    for i in 0..<Int(frames) { samples[i] = Float(0.5 * sin(2 * .pi * frequency * Double(i) / 44100)) }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

/// Render one frame of a node and block until the GPU has finished it. A plain
/// (non-async) function, because the blocking wait is not allowed in async code.
@MainActor func renderAndWait(_ node: CanvasNode, _ context: RenderContext) throws {
    let commandBuffer = try #require(context.queue.makeCommandBuffer())
    node.render(commandBuffer)
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
}

@MainActor @Test func audioIsAnalysedIntoBandsAndDrawn() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let tone = build.appendingPathComponent("test-tone.wav")
    try makeTone(at: tone, frequency: 1000)

    let context = try RenderContext()
    // Muted: the test must make no sound. Analysis is tapped before the mute.
    let node = try AudioNode(id: NodeID(), url: tone, context: context, muted: true)
    #expect(node.isMuted)

    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
        let hasSignal = (node.bands.max() ?? 0) > 0.7 && abs((node.signals["rms"] ?? 0) - 0.354) < 0.05
        if hasSignal { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    let bands = node.bands
    let loudest = try #require(bands.indices.max { bands[$0] < bands[$1] })
    // Band b starts at 20 * 1000^(b/64) Hz, so 1 kHz falls in band 36.
    #expect((35...37).contains(loudest), "loudest band was \(loudest)")
    #expect(bands[loudest] > 0.7)
    #expect(bands[5] < 0.3 && bands[60] < 0.3)  // far from the tone stays low

    let signals = node.signals
    #expect((signals["mid"] ?? 0) > 0.7)                        // 1 kHz is a mid frequency
    #expect((signals["sub"] ?? 1) < 0.3 && (signals["high"] ?? 1) < 0.3)
    #expect(abs((signals["rms"] ?? 0) - 0.354) < 0.05)          // a 0.5-amplitude sine has RMS 0.354

    // Drawn: the loudest band's column is lit near the bottom and dark at the very top.
    try renderAndWait(node, context)
    let texture = try #require(node.outputTexture)
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    let column = Int((Float(loudest) + 0.4) / 64 * Float(texture.width))
    #expect(pixel(column, texture.height - 4)[1] > 150)   // bottom of the bar: bar colour (green-ish)
    #expect(pixel(column, 2)[1] < 60)                     // above the bar: background
    #expect(pixel(Int(5.4 / 64 * Float(texture.width)), texture.height / 2)[1] < 60)  // a quiet band's column is empty mid-height
}

@MainActor @Test func pitchMovesTheToneAndTimingSettingsHold() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let tone = build.appendingPathComponent("test-tone-2.wav")
    try makeTone(at: tone, frequency: 1000)  // 2 seconds
    let node = try AudioNode(id: NodeID(), url: tone, context: try RenderContext(), muted: true)
    func loudest() -> Int { let b = node.bands; return b.indices.max { b[$0] < b[$1] } ?? -1 }
    func wait(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
    func number(_ name: String) -> Double { if case .float(let v)? = node.paramValue(name) { return v }; return .nan }

    try await wait(0.6)
    #expect((35...37).contains(loudest()), "1 kHz: band \(loudest())")
    node.setParam("pitch", .float(12))                       // one octave up: 2 kHz falls in band 42
    try await wait(0.8)
    #expect((41...44).contains(loudest()), "after +12 semitones: band \(loudest())")
    #expect(number("pitch") == 12)

    node.setParam("start", .float(0.5)); node.setParam("end", .float(1.5))
    #expect(number("start") == 0.5 && number("end") == 1.5)
    node.setParam("position", .float(1.0))
    try await wait(0.1)
    #expect((1.0...1.4).contains(number("position")), "position \(number("position"))")
    node.setParam("reverse", .bool(true))                    // same moment, now heard backwards
    try await wait(0.2)
    #expect((0.6...1.2).contains(number("position")), "reversed position \(number("position"))")

    node.setParam("loop", .bool(false))                      // at most 1 s of the trimmed piece is left
    try await wait(1.6)
    #expect(node.paramValue("paused") == .bool(true))
    node.setParam("paused", .bool(false))                    // resuming plays it again
    try await wait(0.2)
    #expect(node.paramValue("paused") == .bool(false))
}

@MainActor @Test func spectrumAnalyzerSeparatesSubBassMeasuresStereoRMSAndOfflineFrames() throws {
    let sampleRate: Float = 48_000
    let n = SpectrumAnalyzer.fftSize
    #expect(n == 4096)

    let analyzer = SpectrumAnalyzer()
    func sine(_ freq: Float, amp: Float) -> [Float] {
        (0..<n).map { i in amp * sin(2 * .pi * freq * Float(i) / sampleRate) }
    }
    let zeros = [Float](repeating: 0, count: n)

    // 1. 35 Hz sub-bass tone must dominate sub (bands 0..<10) and stay low in bass (bands 10..<23)
    let sub35 = sine(35, amp: 0.5)
    analyzer.analyze(channels: [sub35, sub35], sampleRate: sampleRate)
    let subSnap = analyzer.snapshot()
    let subLevel = subSnap.bands[0..<10].max() ?? 0
    let bassFromSub = subSnap.bands[10..<23].max() ?? 0
    #expect(subLevel > 0.7, "expected strong sub-bass peak at 35 Hz, got \(subLevel)")
    #expect(bassFromSub < 0.35, "expected low bass bleed from 35 Hz tone, got \(bassFromSub)")

    // 2. 150 Hz bass tone must dominate bass (bands 10..<23) and stay low in sub (bands 0..<10)
    let bass150 = sine(150, amp: 0.5)
    analyzer.analyze(channels: [bass150, bass150], sampleRate: sampleRate)
    let bassSnap = analyzer.snapshot()
    let subFromBass = bassSnap.bands[0..<10].max() ?? 0
    let bassLevel = bassSnap.bands[10..<23].max() ?? 0
    #expect(bassLevel > 0.7, "expected strong bass peak at 150 Hz, got \(bassLevel)")
    #expect(subFromBass < 0.35, "expected low sub bleed from 150 Hz tone, got \(subFromBass)")

    // 3. Stereo RMS across all channels: silent ch0 + 0.5-amp 1 kHz ch1 must yield non-zero RMS (~0.25)
    let mid1k = sine(1000, amp: 0.5)
    analyzer.analyze(channels: [zeros, mid1k], sampleRate: sampleRate)
    let rightOnlySnap = analyzer.snapshot()
    #expect(abs(rightOnlySnap.rms - 0.25) < 0.03, "expected stereo power RMS ~0.25, got \(rightOnlySnap.rms)")
    #expect((rightOnlySnap.bands[23..<49].max() ?? 0) > 0.6)

    // 4. Sliding 1024-sample ring buffer feeds 4096-pt FFT in live tap mode
    let liveAnalyzer = SpectrumAnalyzer()
    let tapFormat = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)!
    for chunkIdx in 0..<4 {
        let tapBuf = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: 1024)!
        tapBuf.frameLength = 1024
        let c0 = tapBuf.floatChannelData![0]
        let c1 = tapBuf.floatChannelData![1]
        for j in 0..<1024 {
            let s = 0.5 * sin(2 * .pi * 40.0 * Float(chunkIdx * 1024 + j) / sampleRate)
            c0[j] = s
            c1[j] = s
        }
        liveAnalyzer.process(tapBuf)
    }
    let liveSnap = liveAnalyzer.snapshot()
    #expect((liveSnap.bands[0..<10].max() ?? 0) > 0.7)
    #expect(abs(liveSnap.rms - 0.3535) < 0.03)

    // 5. AudioNode deterministic offline frame sampling across different song sections
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let offlineWav = build.appendingPathComponent("test-offline-sections.wav")
    try? FileManager.default.removeItem(at: offlineWav)
    let fileFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let totalFrames = AVAudioFrameCount(96_000)  // 2.0 seconds
    let fileBuf = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: totalFrames)!
    fileBuf.frameLength = totalFrames
    let f0 = fileBuf.floatChannelData![0]
    let f1 = fileBuf.floatChannelData![1]
    for i in 0..<Int(totalFrames) {
        let freq: Double = i < 48_000 ? 40.0 : 2000.0
        let sample = Float(0.5 * sin(2 * .pi * freq * Double(i) / 48_000.0))
        f0[i] = sample
        f1[i] = sample
    }
    do {
        let wavFile = try AVAudioFile(forWriting: offlineWav, settings: fileFormat.settings)
        try wavFile.write(from: fileBuf)
    }

    let context = try RenderContext()
    let audioNode = try AudioNode(id: NodeID(), url: offlineWav, context: context, muted: true)
    audioNode.setOfflineMode(true)

    audioNode.sampleForOfflineFrame(atSeconds: 0.5)
    let early = audioNode.signals
    #expect((early["sub"] ?? 0) > 0.7 && (early["mid"] ?? 1) < 0.35, "t=0.5s signals: \(early)")

    audioNode.sampleForOfflineFrame(atSeconds: 1.5)
    let late = audioNode.signals
    #expect((late["mid"] ?? 0) > 0.7 && (late["sub"] ?? 1) < 0.35, "t=1.5s signals: \(late)")

    var fftBytes = [UInt8](repeating: 0, count: SpectrumAnalyzer.textureWidth * 2 * 4)
    audioNode.fftTexture.getBytes(&fftBytes, bytesPerRow: SpectrumAnalyzer.textureWidth * 4,
                                  from: MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2), mipmapLevel: 0)
    #expect(fftBytes.enumerated().contains { $0.offset % 4 == 0 && $0.element > 100 })
}

@MainActor
@Test func audioChunkedDecodeLengthCapAndAsyncLoad() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-audio-decode-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Write a 6.0-second mono 8 kHz WAV (only ~96 KB, exceeds 5s asyncDecodeThresholdSeconds).
    let wavURL = tmpDir.appendingPathComponent("long-mono.wav")
    let sr = 8_000.0
    let totalFrames = AVAudioFrameCount(Int(sr * 6.0))
    let monoFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    let buf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: totalFrames)!
    buf.frameLength = totalFrames
    let samples = buf.floatChannelData![0]
    for i in 0..<Int(totalFrames) {
        samples[i] = Float(0.4 * sin(2.0 * .pi * 220.0 * Double(i) / sr))
    }
    do {
        let f = try AVAudioFile(forWriting: wavURL, settings: monoFormat.settings)
        try f.write(from: buf)
    }

    // 1. Over-limit file must be rejected cleanly before allocating
    #expect(throws: RenderError.self) {
        _ = try AudioNode.decodeStereoBuffer(url: wavURL, maxDurationSeconds: 2.0)
    }

    // 2. Single-buffer chunked decode duplicates mono cleanly into stereo
    let decoded = try AudioNode.decodeStereoBuffer(url: wavURL)
    #expect(decoded.format.channelCount == 2)
    #expect(decoded.frameLength == totalFrames)
    let left = decoded.floatChannelData![0]
    let right = decoded.floatChannelData![1]
    #expect(abs(left[100] - right[100]) < 1e-6)
    #expect(abs(left[100] - samples[100]) < 1e-4)

    // 3. AudioNode opens >5s files asynchronously via Task.detached without blocking init
    let context = try RenderContext()
    let node = try AudioNode(id: NodeID(), url: wavURL, context: context, muted: true)
    #expect(abs(node.totalDuration - 6.0) < 0.05)
    for _ in 0..<100 where node.isLoading {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!node.isLoading)
    node.setOfflineMode(true)
    node.sampleForOfflineFrame(atSeconds: 3.0)
    #expect((node.signals["rms"] ?? 0) > 0.1)
}

@Test func draftStreamGCodeWaitsForOKAndRejectsNonSerialDevices() throws {
    // /dev/zero and /dev/null are character devices but must be rejected as non-serial
    for bad in ["/dev/zero", "/dev/null", "/dev/random"] {
        #expect(throws: RenderError.self) {
            _ = try DraftNode.streamGCodeLines("G0 X0 Y0\n", toSerialPort: bad, confirm: true)
        }
    }

    // Test line-by-line GRBL "ok" handshake over a non-blocking socketpair
    var fds: [Int32] = [-1, -1]
    #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
    let flags = Darwin.fcntl(fds[0], F_GETFL, 0)
    _ = Darwin.fcntl(fds[0], F_SETFL, flags | O_NONBLOCK)

    let peerFD = fds[1]
    let peerDone = DispatchSemaphore(value: 0)
    let receivedLines = OSAllocatedUnfairLock(initialState: [String]())
    DispatchQueue.global().async {
        defer { peerDone.signal() }
        var acc = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        // Send a GRBL-style startup banner before the first "ok" to ensure banners are skipped
        let banner = Data("Grbl 1.1h ['$' for help]\r\n".utf8)
        banner.withUnsafeBytes { _ = Darwin.write(peerFD, $0.baseAddress!, banner.count) }
        var count = 0
        while count < 3 {
            let n = Darwin.read(peerFD, &chunk, chunk.count)
            if n <= 0 { break }
            acc.append(contentsOf: chunk[0..<n])
            while let nl = acc.firstIndex(of: 0x0A) {
                let line = String(data: acc.subdata(in: acc.startIndex..<nl), encoding: .utf8) ?? ""
                acc.removeSubrange(acc.startIndex...nl)
                receivedLines.withLock { $0.append(line) }
                let ok = Data("ok\r\n".utf8)
                ok.withUnsafeBytes { _ = Darwin.write(peerFD, $0.baseAddress!, ok.count) }
                count += 1
            }
        }
    }

    let gcode = "G21\nG90\nG0 X10.000 Y20.000\n"
    let sent = try DraftNode.streamGCodeLines(gcode, overFD: fds[0], waitForOK: true, ackTimeout: 2.0)
    #expect(sent == 3)
    #expect(peerDone.wait(timeout: .now() + 2.0) == .success)
    let got = receivedLines.withLock { $0 }
    #expect(got == ["G21", "G90", "G0 X10.000 Y20.000"])

    // Verify GRBL "error:" aborts immediately
    var errFDs: [Int32] = [-1, -1]
    #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &errFDs) == 0)
    defer { Darwin.close(errFDs[0]); Darwin.close(errFDs[1]) }
    let eFlags = Darwin.fcntl(errFDs[0], F_GETFL, 0)
    _ = Darwin.fcntl(errFDs[0], F_SETFL, eFlags | O_NONBLOCK)
    let errPeer = errFDs[1]
    DispatchQueue.global().async {
        var chunk = [UInt8](repeating: 0, count: 128)
        _ = Darwin.read(errPeer, &chunk, chunk.count)
        let msg = Data("error:20\r\n".utf8)
        msg.withUnsafeBytes { _ = Darwin.write(errPeer, $0.baseAddress!, msg.count) }
    }
    do {
        _ = try DraftNode.streamGCodeLines("G999\nG0 X0\n", overFD: errFDs[0], waitForOK: true, ackTimeout: 2.0)
        Issue.record("expected RenderError when device replies error:20")
    } catch let err as RenderError {
        #expect(err.description.contains("error:20"))
    }
}

@Test func draftStreamGCodeCancelsPromptlyDuringLongAckTimeout() async throws {
    var fds: [Int32] = [-1, -1]
    #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
    let flags = Darwin.fcntl(fds[0], F_GETFL, 0)
    _ = Darwin.fcntl(fds[0], F_SETFL, flags | O_NONBLOCK)

    let clientFD = fds[0]
    let started = Date()
    let streamTask = Task.detached {
        try DraftNode.streamGCodeLines("G1 X100.000 F100\n", overFD: clientFD, waitForOK: true, ackTimeout: 120.0)
    }
    try await Task.sleep(for: .milliseconds(150))
    streamTask.cancel()
    do {
        _ = try await streamTask.value
        Issue.record("expected cancellation error")
    } catch let err as RenderError {
        #expect(err.description.lowercased().contains("cancelled"))
    }
    #expect(Date().timeIntervalSince(started) < 2.0)

    // Verify GRBL feed-hold ('!', 0x21) + soft-reset (Ctrl-X, 0x18) were written before exit
    let pFlags = Darwin.fcntl(fds[1], F_GETFL, 0)
    _ = Darwin.fcntl(fds[1], F_SETFL, pFlags | O_NONBLOCK)
    var buf = [UInt8](repeating: 0, count: 256)
    let n = Darwin.read(fds[1], &buf, buf.count)
    #expect(n >= 2)
    let received = Array(buf[0..<max(0, n)])
    #expect(received.suffix(2) == [0x21, 0x18])
}

@MainActor
@Test func audioNodeSurfacesBackgroundDecodeError() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-audio-corrupt-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Write a real 6.0s WAV so init takes the async Task.detached path, plus a damaged file
    // whose decode fails in the background task.
    let validURL = tmpDir.appendingPathComponent("header-6s.wav")
    let sr = 8_000.0
    let frames = AVAudioFrameCount(Int(sr * 6.0))
    let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
    buf.frameLength = frames
    do {
        let f = try AVAudioFile(forWriting: validURL, settings: fmt.settings)
        try f.write(from: buf)
    }
    let brokenURL = tmpDir.appendingPathComponent("damaged.mp3")
    try Data("not-a-valid-mp3-stream".utf8).write(to: brokenURL)

    let context = try RenderContext()
    var reported: String? = nil
    let node = try AudioNode(
        id: NodeID(),
        url: validURL,
        backgroundDecodeURL: brokenURL,
        context: context,
        muted: true
    ) { msg in
        reported = msg
    }
    for _ in 0..<100 where node.isLoading {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!node.isLoading)
    #expect(node.decodeError != nil)
    #expect(reported != nil)
    #expect((node.decodeError ?? "").contains("damaged.mp3"))
}

@MainActor
@Test func splatPLYHandlesDuplicatePropertiesAndHugeVertexCount() throws {
    // 1. Binary .ply with duplicate `property float x` AND huge vertex count (9e18)
    let header = """
    ply
    format binary_little_endian 1.0
    element vertex 9000000000000000000
    property float x
    property float x
    property float y
    property float z
    end_header
    """
    var data = Data((header + "\n").utf8)
    func appendFloat(_ v: Float) {
        var bits = v.bitPattern.littleEndian
        data.append(Data(bytes: &bits, count: 4))
    }
    for i in 0..<4 {
        appendFloat(Float(i))       // first x
        appendFloat(999.0)          // duplicate x (ignored)
        appendFloat(Float(i) * 0.5) // y
        appendFloat(1.0)            // z
    }

    let (splats, sourceCount) = try SplatNode.loadGaussianPLY(data: data, maxSplats: 100)
    #expect(sourceCount == 4)
    #expect(splats.count == 4)

    // 2. ASCII .ply with huge vertex count (9e18) and only 2 actual lines
    let ascii = """
    ply
    format ascii 1.0
    element vertex 9000000000000000000
    property float x
    property float y
    property float z
    end_header
    0 0 0
    1 2 3
    """
    let (asciiSplats, _) = try SplatNode.loadGaussianPLY(data: Data(ascii.utf8), maxSplats: 100)
    #expect(asciiSplats.count == 2)
}

@MainActor
@Test func shaderImportedPathBlocksEscapeAndSymlinks() throws {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-isf-import-\(UUID().uuidString)", isDirectory: true)
    let shaderDir = base.appendingPathComponent("shader", isDirectory: true)
    let subDir = shaderDir.appendingPathComponent("textures", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }

    let shaderURL = shaderDir.appendingPathComponent("effect.fs")
    let localTex = subDir.appendingPathComponent("noise.png")
    let outsideFile = base.appendingPathComponent("secret.png")
    try Data("x".utf8).write(to: localTex)
    try Data("secret".utf8).write(to: outsideFile)
    let escapeLink = shaderDir.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

    // Allowed: relative path inside shader folder
    let ok = try ShaderNode.resolveImportedURL(path: "textures/noise.png", shaderURL: shaderURL)
    #expect(ok.lastPathComponent == "noise.png")

    // Blocked: absolute path, parent traversal, and symlink pointing outside
    for bad in [outsideFile.path, "/etc/hosts", "../secret.png", "link.png"] {
        #expect(throws: RenderError.self) {
            _ = try ShaderNode.resolveImportedURL(path: bad, shaderURL: shaderURL)
        }
    }

    // Verify `ShaderNode.check` enforces the exact same rule on an escaping IMPORTED path
    let badISF = """
    /*{
        "ISFVSN": "2",
        "IMPORTED": { "stolen": { "PATH": "../secret.png" } }
    }*/
    void main() {
        gl_FragColor = IMG_NORM_PIXEL(stolen, isf_FragNormCoord);
    }
    """
    try badISF.write(to: shaderURL, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    do {
        _ = try ShaderNode.check(url: shaderURL, context: context)
        Issue.record("ShaderNode.check must reject IMPORTED path escaping shader folder")
    } catch let err as RenderError {
        #expect(err.description.contains("escapes the shader's folder"))
    }
}
