import AVFoundation
import CoreVideo
import KramaCore
import Metal
import QuartzCore

/// A looping video with non-destructive trim/start-end windowing, GPU crop, and pan/zoom.
/// At default crop/pan/zoom each decoded frame is a zero-copy IOSurface-backed Metal texture.
@MainActor
public final class VideoNode: CanvasNode, DefaultValueProviding {
    public let id: NodeID
    public let url: URL
    public private(set) var outputTexture: MTLTexture?
    public static let supportedExtensions: Set<String> = ["mov", "mp4", "m4v"]

    private let context: RenderContext
    private let player: AVPlayer
    private let output: AVPlayerItemVideoOutput
    private let cache: CVMetalTextureCache
    /// Keeps the frame's pixel buffer alive for as long as its texture is on screen.
    private var current: (buffer: CVPixelBuffer, texture: CVMetalTexture)?
    private var rawTexture: MTLTexture?
    private var editedTexture: MTLTexture?
    private var transformPass: MediaTransformPass?
    private var transform = MediaTransform()
    private var transformDirty = false

    nonisolated(unsafe) private var endObserver: NSObjectProtocol?  // set once in init, read in deinit
    nonisolated(unsafe) private var timeObserver: Any?
    nonisolated(unsafe) private weak var observedPlayer: AVPlayer?

    public var isMuted: Bool {
        get { player.isMuted }
        set { player.isMuted = newValue }
    }

    private var paused = false
    private var speed: Float = 1
    private var looping = true
    /// Stopped on the out-point frame because looping is off.
    private var atEnd = false

    // Trim & explicit start/end window state.
    private var assetDurationSeconds: Double?
    private var trimStartFrac: Double = 0
    private var trimEndFrac: Double = 0
    private var explicitStartSec: Double?
    private var explicitEndSec: Double?

    /// Called on the main actor when playback reaches the end of the clip (or trimmed out-point).
    public var onEnded: (() -> Void)?
    private var lastEndSignalTime: TimeInterval = -1

    private func fireEndedOnce() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEndSignalTime > 0.25 else { return }
        lastEndSignalTime = now
        onEnded?()
    }

    /// Known total duration of the underlying video in seconds (`nil` while metadata loads).
    public var durationSeconds: Double? {
        if let assetDurationSeconds, assetDurationSeconds.isFinite, assetDurationSeconds > 0 {
            return assetDurationSeconds
        }
        guard let d = player.currentItem?.duration, d.isNumeric, d.seconds.isFinite, d.seconds > 0 else {
            return nil
        }
        return d.seconds
    }

    /// Active playback window `(start, end)` in seconds.
    public var trimmedRangeSeconds: (start: Double, end: Double)? {
        guard let dur = durationSeconds, dur > 0 else { return nil }
        let maxStart = max(0, dur - 0.05)
        let s = min(maxStart, max(0, explicitStartSec ?? (trimStartFrac * dur)))
        let e = max(s + 0.05, min(dur, explicitEndSec ?? ((1.0 - trimEndFrac) * dur)))
        return (s, e)
    }

    /// Length of the active trimmed segment in seconds (used by beat-sync in `ClipNode`).
    public var trimmedDurationSeconds: Double? {
        trimmedRangeSeconds.map { max(0.05, $0.end - $0.start) } ?? durationSeconds
    }

    public var paramSpecs: [ParamSpec] {
        let durMax = max(1.0, durationSeconds ?? 3600.0)
        let minEnd = min(0.05, durMax)
        return [
            ParamSpec("paused", .bool, "stop and hold the current frame", group: "Playback"),
            ParamSpec("muted", .bool, "no sound", group: "Sound"),
            ParamSpec("volume", .number(0...1), "sound level", group: "Sound"),
            ParamSpec("speed", .number(0.25...4), "playback speed, 1 is normal", group: "Playback"),
            ParamSpec("loop", .bool, "start again at the end", group: "Playback"),
            ParamSpec("start_sec", .number(0...durMax), "start time (in-point) in seconds", group: "Trim"),
            ParamSpec("end_sec", .number(minEnd...durMax), "end time (out-point) in seconds", group: "Trim"),
            ParamSpec("trim_start", .number(0...0.95), "trim fraction from beginning (0 to 0.95)", group: "Trim"),
            ParamSpec("trim_end", .number(0...0.95), "trim fraction from end (0 to 0.95)", group: "Trim"),
        ] + MediaTransform.paramSpecs
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        if transform.setParam(name, value) {
            transformDirty = true
            return
        }
        switch (name, value) {
        case ("paused", .bool(let on)):
            paused = on
            if on { player.pause() } else { resume() }
        case ("muted", .bool(let on)): player.isMuted = on
        case ("volume", .float(let v)): player.volume = Float(v)
        case ("speed", .float(let v)):
            speed = Float(v)
            if !paused { player.rate = speed }
        case ("loop", .bool(let on)):
            looping = on
            if on, !paused, atEnd { resume() }
        case ("start_sec", .float(let v)):
            let raw = max(0, v)
            if let dur = durationSeconds {
                let s = min(max(0, dur - 0.05), raw)
                explicitStartSec = s
                trimStartFrac = dur > 0 ? min(0.95, s / dur) : 0
                if let range = trimmedRangeSeconds, range.end < s + 0.05 {
                    let e = min(dur, s + 0.05)
                    explicitEndSec = e
                    trimEndFrac = dur > 0 ? max(0, (dur - e) / dur) : 0
                }
            } else {
                explicitStartSec = raw
            }
            applyTrimBounds(seekToStartNow: true)
        case ("end_sec", .float(let v)):
            let raw = max(0.05, v)
            if let dur = durationSeconds {
                let startSec = trimmedRangeSeconds?.start ?? 0
                let e = max(startSec + 0.05, min(dur, raw))
                explicitEndSec = e
                trimEndFrac = dur > 0 ? min(0.95, max(0, (dur - e) / dur)) : 0
            } else {
                explicitEndSec = raw
            }
            applyTrimBounds(seekToStartNow: false)
        case ("trim_start", .float(let v)):
            trimStartFrac = min(max(v, 0), 0.95)
            if trimStartFrac + trimEndFrac > 0.95 { trimEndFrac = max(0, 0.95 - trimStartFrac) }
            explicitStartSec = durationSeconds.map { trimStartFrac * $0 }
            if explicitEndSec != nil, let dur = durationSeconds {
                explicitEndSec = (1.0 - trimEndFrac) * dur
            }
            applyTrimBounds(seekToStartNow: true)
        case ("trim_end", .float(let v)):
            trimEndFrac = min(max(v, 0), 0.95)
            if trimStartFrac + trimEndFrac > 0.95 { trimStartFrac = max(0, 0.95 - trimEndFrac) }
            explicitEndSec = durationSeconds.map { (1.0 - trimEndFrac) * $0 }
            if explicitStartSec != nil, let dur = durationSeconds {
                explicitStartSec = trimStartFrac * dur
            }
            applyTrimBounds(seekToStartNow: false)
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        if let v = transform.paramValue(name) { return v }
        switch name {
        case "paused": return .bool(player.rate == 0)
        case "muted": return .bool(player.isMuted)
        case "volume": return .float(Double(player.volume))
        case "speed": return .float(Double(speed))
        case "loop": return .bool(looping)
        case "start_sec":
            if let range = trimmedRangeSeconds { return .float(range.start) }
            return .float(explicitStartSec ?? 0)
        case "end_sec":
            if let range = trimmedRangeSeconds { return .float(range.end) }
            return .float(explicitEndSec ?? (durationSeconds ?? 1.0))
        case "trim_start":
            if let dur = durationSeconds, dur > 0, let range = trimmedRangeSeconds {
                return .float(min(0.95, max(0, range.start / dur)))
            }
            return .float(trimStartFrac)
        case "trim_end":
            if let dur = durationSeconds, dur > 0, let range = trimmedRangeSeconds {
                return .float(min(0.95, max(0, (dur - range.end) / dur)))
            }
            return .float(trimEndFrac)
        default: return nil
        }
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        if let v = MediaTransform.defaultValue(name) { return v }
        switch name {
        case "paused", "muted": return .bool(false)
        case "loop": return .bool(true)
        case "volume", "speed": return .float(1)
        case "start_sec", "trim_start", "trim_end": return .float(0)
        case "end_sec": return .float(durationSeconds ?? 1.0)
        default: return nil
        }
    }

    /// Syncs AVPlayer's forwardPlaybackEndTime and keeps the playhead inside the active trim window.
    private func applyTrimBounds(seekToStartNow: Bool) {
        guard let item = player.currentItem, let dur = durationSeconds, let range = trimmedRangeSeconds else { return }
        if range.end < dur - 0.02 {
            item.forwardPlaybackEndTime = CMTime(seconds: range.end, preferredTimescale: 600)
        } else {
            item.forwardPlaybackEndTime = .invalid
        }
        let nowSec = player.currentTime().seconds
        if seekToStartNow || !nowSec.isFinite || nowSec < range.start - 0.02 {
            let target = CMTime(seconds: range.start, preferredTimescale: 600)
            atEnd = false
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else if nowSec >= range.end - 0.02 {
            if looping {
                let target = CMTime(seconds: range.start, preferredTimescale: 600)
                atEnd = false
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                if !paused { player.rate = speed }
            } else {
                let target = CMTime(seconds: range.end, preferredTimescale: 600)
                atEnd = true
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                player.pause()
            }
        }
    }

    /// Play from where it is, or from the trimmed in-point if it had stopped at the out-point.
    private func resume() {
        if atEnd {
            let start = CMTime(seconds: trimmedRangeSeconds?.start ?? 0, preferredTimescale: 600)
            player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
            atEnd = false
        }
        player.rate = speed
    }

    public init(id: NodeID, url: URL, context: RenderContext, muted: Bool = false) throws {
        self.id = id
        self.url = url
        self.context = context
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, context.device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw RenderError(description: "could not create a video texture cache")
        }
        self.cache = cache
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        let item = AVPlayerItem(url: url)
        item.add(output)
        let avPlayer = AVPlayer(playerItem: item)
        player = avPlayer
        observedPlayer = avPlayer
        player.isMuted = muted
        player.actionAtItemEnd = .none  // stay on the item so loop/trim rewinding works

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self, weak avPlayer] _ in
            MainActor.assumeIsolated {
                guard let self, !self.atEnd else { return }
                self.fireEndedOnce()
                guard self.looping else {
                    self.atEnd = true
                    avPlayer?.pause()
                    return
                }
                let start = CMTime(seconds: self.trimmedRangeSeconds?.start ?? 0, preferredTimescale: 600)
                avPlayer?.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
                avPlayer?.rate = self.speed
            }
        }

        // Periodic boundary check in case playhead changes rapidly or trim is tight.
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.paused, !self.atEnd, let dur = self.durationSeconds, let range = self.trimmedRangeSeconds else { return }
                guard range.start > 0.01 || range.end < dur - 0.02 else { return }
                let sec = time.seconds
                guard sec.isFinite else { return }
                if sec >= range.end - 0.02 {
                    self.fireEndedOnce()
                    if self.looping {
                        let target = CMTime(seconds: range.start, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.player.rate = self.speed
                    } else {
                        self.atEnd = true
                        self.player.pause()
                    }
                }
            }
        }

        // Load exact asset duration asynchronously for trim seconds UI & pending explicit trims.
        let asset = item.asset
        Task { @MainActor [weak self] in
            guard let cmDur = try? await asset.load(.duration),
                  cmDur.isNumeric, cmDur.seconds.isFinite, cmDur.seconds > 0 else { return }
            guard let self else { return }
            self.assetDurationSeconds = cmDur.seconds
            let hasCustomTrim = self.explicitStartSec != nil || self.explicitEndSec != nil
                || self.trimStartFrac > 0.0005 || self.trimEndFrac > 0.0005
            if hasCustomTrim {
                self.applyTrimBounds(seekToStartNow: self.explicitStartSec != nil || self.trimStartFrac > 0.0005)
            }
        }

        player.play()
    }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let timeObserver, let observedPlayer { observedPlayer.removeTimeObserver(timeObserver) }
    }

    /// Player state in words, for diagnostics.
    public var statusDescription: String {
        let item = player.currentItem
        return "player \(player.status.rawValue) rate \(player.rate) item \(item?.status.rawValue ?? -1) "
            + "error \(item?.error.map { "\($0)" } ?? "none") time \(itemTime.seconds) size \(item?.presentationSize ?? .zero)"
    }

    /// Rewinds playback to the trimmed in-point, optionally resuming immediately.
    public func seekToStart(play: Bool = true) {
        atEnd = false
        let start = CMTime(seconds: trimmedRangeSeconds?.start ?? 0, preferredTimescale: 600)
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        if play {
            paused = false
            player.rate = speed
        }
    }

    private var itemTime: CMTime { output.itemTime(forHostTime: CACurrentMediaTime()) }

    /// True when the decoder has a new frame OR crop/pan/zoom changed while holding a frame.
    public var needsRender: Bool {
        output.hasNewPixelBuffer(forItemTime: itemTime) || (transformDirty && rawTexture != nil)
    }

    /// Renders zero-copy IOSurface at identity, or applies GPU crop/pan/zoom when non-identity.
    public func render(_ commandBuffer: MTLCommandBuffer) {
        let time = itemTime
        if output.hasNewPixelBuffer(forItemTime: time),
           let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            var wrapped: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, RenderContext.pixelFormat,
                                                      CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &wrapped)
            if let wrapped, let texture = CVMetalTextureGetTexture(wrapped) {
                current = (buffer, wrapped)
                rawTexture = texture
                transformDirty = !transform.isIdentity || transformDirty
            }
        }

        guard let raw = rawTexture else { return }
        if transform.isIdentity {
            transformDirty = false
            outputTexture = raw
            return
        }

        transformDirty = false
        if transformPass == nil {
            transformPass = try? MediaTransformPass(context: context)
        }
        guard let pass = transformPass else {
            outputTexture = raw
            return
        }

        let b = transform.clampedCropBounds
        let targetW = max(16, Int((Double(raw.width) * Double(b.u1 - b.u0)).rounded()))
        let targetH = max(16, Int((Double(raw.height) * Double(b.v1 - b.v0)).rounded()))
        if editedTexture == nil || editedTexture?.width != targetW || editedTexture?.height != targetH {
            editedTexture = try? context.makeTarget(width: targetW, height: targetH)
        }
        guard let target = editedTexture else { return }
        pass.encode(source: raw, into: target, transform: transform, commandBuffer: commandBuffer)
        outputTexture = target
    }
}
