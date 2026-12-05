import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import os

/// Supported GPU recording codecs (`KRAMA_SPEC.md` Phase 6 step 7).
public enum VideoRecordCodec: String, Sendable, CaseIterable, Codable {
    case prores
    case prores4444
    case hevc
    case h264

    public var fileExtension: String {
        (self == .prores || self == .prores4444) ? "mov" : "mp4"
    }

    public var avCodec: AVVideoCodecType {
        switch self {
        case .prores: return .proRes422
        case .prores4444: return .proRes4444
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }

    public var fileType: AVFileType {
        (self == .prores || self == .prores4444) ? .mov : .mp4
    }
}

public struct VideoRecordingSummary: Sendable, Codable, Equatable {
    public let path: String
    public let codec: String
    public let width: Int
    public let height: Int
    public let frames: Int
    public let droppedFrames: Int
    public let durationSeconds: Double
}

public struct VideoRecorderError: Error, CustomStringConvertible {
    public let description: String
}

/// Zero-copy GPU-to-movie recorder using `CVMetalTextureCache` + `AVAssetWriter`
/// (`krm record` / toolbar REC). All GPU blitting happens in the caller's Metal command buffer,
/// and completed frames append asynchronously on a private writer queue so rendering never stalls.
@MainActor
public final class VideoRecorder {
    public let url: URL
    public let codec: VideoRecordCodec
    public let width: Int
    public let height: Int
    public let targetNodeName: String?
    public let targetFPS: Int
    public let offline: Bool

    private let compositor: Compositor
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let textureCache: CVMetalTextureCache
    private let writerQueue = DispatchQueue(label: "krama.video.recorder")
    private let offlineSemaphore = DispatchSemaphore(value: 3)

    private struct Metrics: Sendable {
        var stopped = false
        var failed = false
        var failureMessage: String?
        var inFlight = 0
        var framesWritten = 0
        var droppedFrames = 0
        var firstTimestamp: CFTimeInterval?
        var lastElapsed: Double = 0
        var lastAppendedDelta: Double?
    }
    private let metrics = OSAllocatedUnfairLock(initialState: Metrics())

    /// Non-nil once the underlying `AVAssetWriter` enters `.failed` (e.g. disk full).
    public var failureError: String? {
        metrics.withLock { $0.failed ? ($0.failureMessage ?? "Recording failed") : nil }
    }

    public init(url: URL, width: Int, height: Int, codec: VideoRecordCodec = .prores,
                targetFPS: Int = 0, targetNodeName: String? = nil, offline: Bool = false, context: RenderContext) throws {
        // Video encoders require even pixel dimensions; H.264 hardware encoder caps at 4096x2304.
        let maxW = codec == .h264 ? 4096 : width
        let maxH = codec == .h264 ? 2304 : height
        let evenW = max(2, (min(width, maxW) / 2) * 2)
        let evenH = max(2, (min(height, maxH) / 2) * 2)
        self.url = url
        self.codec = codec
        self.width = evenW
        self.height = evenH
        self.targetFPS = max(0, targetFPS)
        self.targetNodeName = targetNodeName
        self.offline = offline
        self.compositor = try Compositor(context: context)

        if FileManager.default.fileExists(atPath: url.path) {
            throw VideoRecorderError(description: "\(url.path) already exists")
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: codec.fileType)
        let outputSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = !offline
        guard writer.canAdd(input) else {
            throw VideoRecorderError(description: "AVAssetWriter cannot accept \(codec.rawValue) video input")
        }
        writer.add(input)

        let sourceAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: evenW,
            kCVPixelBufferHeightKey as String: evenH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: sourceAttrs)

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, context.device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw VideoRecorderError(description: "CVMetalTextureCacheCreate failed (\(status))")
        }

        guard writer.startWriting() else {
            throw VideoRecorderError(description: writer.error?.localizedDescription ?? "failed to start AVAssetWriter")
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.textureCache = cache
    }

    public var elapsedSeconds: Double {
        metrics.withLock { $0.lastElapsed }
    }

    public var frameCount: Int {
        metrics.withLock { $0.framesWritten }
    }

    /// Encode `texture` into a pooled `CVPixelBuffer` directly on GPU and schedule append on completion.
    public func append(texture: MTLTexture, timestamp: CFTimeInterval, on commandBuffer: MTLCommandBuffer) {
        let fpsLimit = targetFPS
        let shouldEnqueue = metrics.withLock { m -> Bool in
            if m.stopped || m.inFlight >= 3 {
                if !m.stopped { m.droppedFrames += 1 }
                return false
            }
            if fpsLimit > 0, let first = m.firstTimestamp, let prev = m.lastAppendedDelta {
                let delta = max(0, timestamp - first)
                if delta - prev < (0.9 / Double(fpsLimit)) {
                    return false
                }
            }
            m.inFlight += 1
            return true
        }
        guard shouldEnqueue else { return }

        guard let pool = adaptor.pixelBufferPool else {
            metrics.withLock { $0.inFlight -= 1; $0.droppedFrames += 1 }
            return
        }
        var maybeBuffer: CVPixelBuffer?
        let poolResult = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &maybeBuffer)
        guard poolResult == kCVReturnSuccess, let pixelBuffer = maybeBuffer else {
            metrics.withLock { $0.inFlight -= 1; $0.droppedFrames += 1 }
            return
        }

        var cvTexture: CVMetalTexture?
        let mapStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            RenderContext.pixelFormat,
            width,
            height,
            0,
            &cvTexture
        )
        guard mapStatus == kCVReturnSuccess, let cvTexture, let dstTexture = CVMetalTextureGetTexture(cvTexture) else {
            metrics.withLock { $0.inFlight -= 1; $0.droppedFrames += 1 }
            return
        }

        let sw = CGFloat(texture.width), sh = CGFloat(texture.height)
        let dw = CGFloat(width), dh = CGFloat(height)
        let scale = min(dw / max(1, sw), dh / max(1, sh))
        let rw = (sw * scale) / dw
        let rh = (sh * scale) / dh
        let placement = Placement(
            texture: texture,
            rect: CGRect(x: (1.0 - rw) / 2.0, y: (1.0 - rh) / 2.0, width: rw, height: rh)
        )
        compositor.draw([placement], into: dstTexture, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1), commandBuffer: commandBuffer)

        let elapsed = metrics.withLock { m -> Double in
            if m.firstTimestamp == nil { m.firstTimestamp = timestamp }
            let delta = max(0, timestamp - (m.firstTimestamp ?? timestamp))
            m.lastElapsed = delta
            m.lastAppendedDelta = delta
            return delta
        }
        let pts = CMTime(seconds: elapsed, preferredTimescale: 600)

        nonisolated(unsafe) let retainedPixelBuffer = pixelBuffer
        nonisolated(unsafe) let retainedInput = input
        nonisolated(unsafe) let retainedAdaptor = adaptor
        nonisolated(unsafe) let retainedWriter = writer
        let metricsLock = metrics
        let q = writerQueue
        commandBuffer.addCompletedHandler { _ in
            q.async {
                defer { metricsLock.withLock { $0.inFlight -= 1 } }
                let stopped = metricsLock.withLock { $0.stopped }
                if retainedWriter.status == .failed {
                    let msg = retainedWriter.error?.localizedDescription ?? "AVAssetWriter failed"
                    metricsLock.withLock {
                        $0.failed = true
                        if $0.failureMessage == nil { $0.failureMessage = msg }
                        if !$0.stopped { $0.droppedFrames += 1 }
                    }
                    return
                }
                guard !stopped, retainedWriter.status == .writing, retainedInput.isReadyForMoreMediaData else {
                    metricsLock.withLock { if !$0.stopped { $0.droppedFrames += 1 } }
                    return
                }
                if retainedAdaptor.append(retainedPixelBuffer, withPresentationTime: pts) {
                    metricsLock.withLock { $0.framesWritten += 1 }
                } else {
                    let failedNow = retainedWriter.status == .failed
                    let msg = retainedWriter.error?.localizedDescription
                    metricsLock.withLock {
                        $0.droppedFrames += 1
                        if failedNow {
                            $0.failed = true
                            if $0.failureMessage == nil { $0.failureMessage = msg ?? "AVAssetWriter failed" }
                        }
                    }
                }
            }
        }
    }

    /// Encode `texture` for an offline deterministic frame into a pooled `CVPixelBuffer` on `commandBuffer`.
    /// Call the returned closure after `commandBuffer.waitUntilCompleted()` to queue encoding without dropping frames.
    public func encodeOfflineFrame(texture: MTLTexture, presentationTime pts: CMTime, on commandBuffer: MTLCommandBuffer) throws -> () -> Void {
        offlineSemaphore.wait()
        do {
            guard let pool = adaptor.pixelBufferPool else {
                throw VideoRecorderError(description: "AVAssetWriterInputPixelBufferAdaptor has no pixelBufferPool")
            }
            var maybeBuffer: CVPixelBuffer?
            let poolResult = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &maybeBuffer)
            guard poolResult == kCVReturnSuccess, let pixelBuffer = maybeBuffer else {
                throw VideoRecorderError(description: "CVPixelBufferPoolCreatePixelBuffer failed (\(poolResult))")
            }
            var cvTexture: CVMetalTexture?
            let mapStatus = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                textureCache,
                pixelBuffer,
                nil,
                RenderContext.pixelFormat,
                width,
                height,
                0,
                &cvTexture
            )
            guard mapStatus == kCVReturnSuccess, let cvTexture, let dstTexture = CVMetalTextureGetTexture(cvTexture) else {
                throw VideoRecorderError(description: "CVMetalTextureCacheCreateTextureFromImage failed (\(mapStatus))")
            }

            let sw = CGFloat(texture.width), sh = CGFloat(texture.height)
            let dw = CGFloat(width), dh = CGFloat(height)
            let scale = min(dw / max(1, sw), dh / max(1, sh))
            let rw = (sw * scale) / dw
            let rh = (sh * scale) / dh
            let placement = Placement(
                texture: texture,
                rect: CGRect(x: (1.0 - rw) / 2.0, y: (1.0 - rh) / 2.0, width: rw, height: rh)
            )
            compositor.draw([placement], into: dstTexture, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1), commandBuffer: commandBuffer)

            let elapsed = max(0, CMTimeGetSeconds(pts))
            metrics.withLock { m in
                if elapsed > m.lastElapsed { m.lastElapsed = elapsed }
            }

            nonisolated(unsafe) let retainedPixelBuffer = pixelBuffer
            nonisolated(unsafe) let retainedInput = input
            nonisolated(unsafe) let retainedAdaptor = adaptor
            nonisolated(unsafe) let retainedWriter = writer
            let metricsLock = metrics
            let q = writerQueue
            let sem = offlineSemaphore
            return {
                q.async {
                    defer { sem.signal() }
                    while !retainedInput.isReadyForMoreMediaData && retainedWriter.status == .writing {
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                    if retainedWriter.status == .failed {
                        let msg = retainedWriter.error?.localizedDescription ?? "AVAssetWriter failed"
                        metricsLock.withLock {
                            $0.failed = true
                            if $0.failureMessage == nil { $0.failureMessage = msg }
                            $0.droppedFrames += 1
                        }
                        return
                    }
                    guard retainedWriter.status == .writing, retainedInput.isReadyForMoreMediaData else {
                        metricsLock.withLock { $0.droppedFrames += 1 }
                        return
                    }
                    if retainedAdaptor.append(retainedPixelBuffer, withPresentationTime: pts) {
                        metricsLock.withLock { $0.framesWritten += 1 }
                    } else {
                        let msg = retainedWriter.error?.localizedDescription ?? "AVAssetWriter append failed"
                        metricsLock.withLock {
                            $0.droppedFrames += 1
                            $0.failed = true
                            if $0.failureMessage == nil { $0.failureMessage = msg }
                        }
                    }
                }
            }
        } catch {
            offlineSemaphore.signal()
            throw error
        }
    }

    public func stop() async throws -> VideoRecordingSummary {
        metrics.withLock { $0.stopped = true }
        // Drain any scheduled completed-frame appends before finishing the asset writer.
        await withCheckedContinuation { continuation in
            writerQueue.async {
                continuation.resume()
            }
        }
        if writer.status == .writing {
            input.markAsFinished()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting {
                    continuation.resume()
                }
            }
        }
        if let err = writer.error, writer.status == .failed {
            throw VideoRecorderError(description: err.localizedDescription)
        }
        let snap = metrics.withLock { $0 }
        return VideoRecordingSummary(
            path: url.path,
            codec: codec.rawValue,
            width: width,
            height: height,
            frames: snap.framesWritten,
            droppedFrames: snap.droppedFrames,
            durationSeconds: snap.lastElapsed
        )
    }

    public func stopSync(endSessionAt endTime: CMTime? = nil) throws -> VideoRecordingSummary {
        metrics.withLock { $0.stopped = true }
        let drained = DispatchSemaphore(value: 0)
        writerQueue.async { drained.signal() }
        drained.wait()

        if writer.status == .writing {
            input.markAsFinished()
            if let endTime {
                writer.endSession(atSourceTime: endTime)
            }
            let finished = DispatchSemaphore(value: 0)
            writer.finishWriting { finished.signal() }
            finished.wait()
        }

        if let err = writer.error, writer.status == .failed {
            throw VideoRecorderError(description: err.localizedDescription)
        }
        let snap = metrics.withLock { $0 }
        let reportedDuration = endTime.map { max(snap.lastElapsed, CMTimeGetSeconds($0)) } ?? snap.lastElapsed
        return VideoRecordingSummary(
            path: url.path,
            codec: codec.rawValue,
            width: width,
            height: height,
            frames: snap.framesWritten,
            droppedFrames: snap.droppedFrames,
            durationSeconds: reportedDuration
        )
    }
}

/// Native AVFoundation audio+video muxer: remuxes compressed video passthrough (`outputSettings: nil`)
/// together with decoded audio encoded cleanly for `.mp4` (AAC) or `.mov` (24-bit Linear PCM).
public enum AudioMuxer {
    private final class PumpState: @unchecked Sendable {
        var finished = false
    }

    private final class LoadedMuxAssets: @unchecked Sendable {
        var videoTrack: AVAssetTrack?
        var videoDuration: CMTime = .zero
        var videoFormatHint: CMFormatDescription?
        var audioTrack: AVAssetTrack?
        var audioDuration: CMTime = .zero
        var error: Error?
    }

    public static func mux(
        videoURL: URL,
        audioURL: URL,
        audioStartSeconds: Double = 0,
        targetDurationSeconds: Double? = nil,
        outputURL: URL,
        codec: VideoRecordCodec
    ) throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            throw VideoRecorderError(description: "\(outputURL.path) already exists")
        }

        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        let loaded = LoadedMuxAssets()
        let loadSem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                async let vTracks = videoAsset.loadTracks(withMediaType: .video)
                async let vDur = videoAsset.load(.duration)
                async let aTracks = audioAsset.loadTracks(withMediaType: .audio)
                async let aDur = audioAsset.load(.duration)
                let (vt, vd, at, ad) = try await (vTracks, vDur, aTracks, aDur)
                loaded.videoTrack = vt.first
                loaded.videoDuration = vd
                loaded.audioTrack = at.first
                loaded.audioDuration = ad
                if let firstVT = vt.first {
                    loaded.videoFormatHint = try await firstVT.load(.formatDescriptions).first
                }
            } catch {
                loaded.error = error
            }
            loadSem.signal()
        }
        loadSem.wait()

        if let err = loaded.error {
            throw VideoRecorderError(description: "failed to load media for muxing: \(err.localizedDescription)")
        }
        guard let videoTrack = loaded.videoTrack else {
            throw VideoRecorderError(description: "no video track found in \(videoURL.lastPathComponent)")
        }
        guard let audioTrack = loaded.audioTrack else {
            throw VideoRecorderError(description: "no audio track found in \(audioURL.lastPathComponent)")
        }

        let videoDurationSec = max(0, CMTimeGetSeconds(loaded.videoDuration))
        let audioDurationSec = max(0, CMTimeGetSeconds(loaded.audioDuration))
        guard audioDurationSec > 0.001 else {
            throw VideoRecorderError(description: "audio track in \(audioURL.lastPathComponent) has zero duration")
        }
        let desiredSec = min(targetDurationSeconds ?? videoDurationSec, videoDurationSec)
        let clampedStart = max(0, min(audioStartSeconds, audioDurationSec))
        let availableAudio = max(0, audioDurationSec - clampedStart)
        let muxAudioSec = min(desiredSec, availableAudio)
        let videoFormatHint = loaded.videoFormatHint

        let videoReader = try AVAssetReader(asset: videoAsset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else {
            throw VideoRecorderError(description: "cannot read video track for muxing")
        }
        videoReader.add(videoOutput)

        let audioReader = try AVAssetReader(asset: audioAsset)
        if muxAudioSec > 0.001 {
            audioReader.timeRange = CMTimeRange(
                start: CMTime(seconds: clampedStart, preferredTimescale: 48000),
                duration: CMTime(seconds: muxAudioSec, preferredTimescale: 48000)
            )
        }
        let audioReadSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioReadSettings)
        audioOutput.alwaysCopiesSampleData = false
        guard audioReader.canAdd(audioOutput) else {
            throw VideoRecorderError(description: "cannot decode audio track \(audioURL.lastPathComponent)")
        }
        audioReader.add(audioOutput)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: codec.fileType)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatHint)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw VideoRecorderError(description: "AVAssetWriter cannot passthrough \(codec.rawValue) video")
        }
        writer.add(videoInput)

        let audioWriteSettings: [String: Any] = codec.fileType == .mov
            ? [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            : [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioWriteSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw VideoRecorderError(description: "AVAssetWriter cannot add audio track for \(codec.rawValue)")
        }
        writer.add(audioInput)

        guard videoReader.startReading() else {
            throw VideoRecorderError(description: videoReader.error?.localizedDescription ?? "failed to read video")
        }
        if muxAudioSec > 0.001 {
            guard audioReader.startReading() else {
                videoReader.cancelReading()
                throw VideoRecorderError(description: audioReader.error?.localizedDescription ?? "failed to read audio")
            }
        }
        guard writer.startWriting() else {
            videoReader.cancelReading()
            audioReader.cancelReading()
            throw VideoRecorderError(description: writer.error?.localizedDescription ?? "failed to start mux writer")
        }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        let videoQueue = DispatchQueue(label: "krama.mux.video")
        let audioQueue = DispatchQueue(label: "krama.mux.audio")

        group.enter()
        let vState = PumpState()
        nonisolated(unsafe) let vIn = videoInput
        nonisolated(unsafe) let vOut = videoOutput
        vIn.requestMediaDataWhenReady(on: videoQueue) {
            guard !vState.finished else { return }
            while vIn.isReadyForMoreMediaData {
                if let sample = vOut.copyNextSampleBuffer() {
                    if !vIn.append(sample) {
                        vState.finished = true
                        vIn.markAsFinished()
                        group.leave()
                        return
                    }
                } else {
                    vState.finished = true
                    vIn.markAsFinished()
                    group.leave()
                    return
                }
            }
        }

        if muxAudioSec > 0.001 {
            group.enter()
            let aState = PumpState()
            let shiftOffset = clampedStart > 0.0001 ? CMTime(seconds: clampedStart, preferredTimescale: 48000) : .zero
            nonisolated(unsafe) let aIn = audioInput
            nonisolated(unsafe) let aOut = audioOutput
            aIn.requestMediaDataWhenReady(on: audioQueue) {
                guard !aState.finished else { return }
                while aIn.isReadyForMoreMediaData {
                    if let sample = aOut.copyNextSampleBuffer() {
                        let toAppend = Self.shiftSampleBuffer(sample, by: shiftOffset) ?? sample
                        if !aIn.append(toAppend) {
                            aState.finished = true
                            aIn.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        aState.finished = true
                        aIn.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        } else {
            audioInput.markAsFinished()
        }

        group.wait()

        if videoReader.status == .failed {
            writer.cancelWriting()
            throw VideoRecorderError(description: videoReader.error?.localizedDescription ?? "video reader failed during mux")
        }
        if muxAudioSec > 0.001 && audioReader.status == .failed {
            writer.cancelWriting()
            throw VideoRecorderError(description: audioReader.error?.localizedDescription ?? "audio reader failed during mux")
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting { finishSem.signal() }
        finishSem.wait()

        if writer.status == .failed {
            throw VideoRecorderError(description: writer.error?.localizedDescription ?? "mux finishWriting failed")
        }
    }

    private static func shiftSampleBuffer(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return sample }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return sample }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: Int(count))
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in 0..<Int(count) {
            if timing[i].presentationTimeStamp.isValid {
                let shifted = CMTimeSubtract(timing[i].presentationTimeStamp, offset)
                timing[i].presentationTimeStamp = CMTimeCompare(shifted, .zero) < 0 ? .zero : shifted
            }
            if timing[i].decodeTimeStamp.isValid {
                let shifted = CMTimeSubtract(timing[i].decodeTimeStamp, offset)
                timing[i].decodeTimeStamp = CMTimeCompare(shifted, .zero) < 0 ? .zero : shifted
            }
        }
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timing,
            sampleBufferOut: &out
        )
        return status == noErr ? out : sample
    }
}
