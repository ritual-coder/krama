import Foundation
import KramaCore
import Metal
import QuartzCore

/// A playable Show Deck clip wrapping a video, image, or shader with clock-quantized triggering,
/// autopilot chaining, and beat-matched video loop scaling (`KRAMA_SPEC.md` Phase 6.2).
@MainActor
public final class ClipNode: CanvasNode, StatusBadgeProviding, DefaultValueProviding {
    public let id: NodeID
    public let url: URL
    public let sourceKind: String
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private let inner: CanvasNode
    private var active = true
    private var quantize: LaunchQuantization = .bar1
    private var autopilot: ClipAutopilot = .off
    private var beatSync = false
    private var targetBeats: Double = 8.0
    private var bpm: Double = 120.0
    private var lastAppliedBeatSpeed: Double?
    private var lastRenderBeat: Double?
    private var startBeat: Double?
    private var endedNotified = false
    private var clearedTexture: MTLTexture?

    public var onEnded: (() -> Void)?

    public init(id: NodeID, url: URL, context: RenderContext, muted: Bool = true) throws {
        self.id = id
        self.url = url
        self.context = context
        let ext = url.pathExtension.lowercased()
        if VideoNode.supportedExtensions.contains(ext) {
            sourceKind = "video"
            let vid = try VideoNode(id: id, url: url, context: context, muted: muted)
            inner = vid
        } else if ShaderNode.supportedExtensions.contains(ext) {
            sourceKind = "shader"
            inner = try ShaderNode(id: id, url: url, context: context)
        } else {
            sourceKind = "image"
            inner = try ImageNode(id: id, url: url, context: context)
        }
        if let vid = inner as? VideoNode {
            vid.onEnded = { [weak self] in
                self?.onEnded?()
            }
        }
        updateBadge()
    }

    public func stop() {
        (inner as? ShaderNode)?.stop()
    }

    public var needsRender: Bool {
        if !active { return outputTexture !== clearedTexture }
        return inner.needsRender || outputTexture == nil
    }

    public func setPixelSize(width: Int, height: Int) {
        (inner as? ShaderNode)?.setPixelSize(width: width, height: height)
    }

    public func retrigger(currentBeat: Double = 0) {
        active = true
        endedNotified = false
        startBeat = currentBeat
        lastRenderBeat = currentBeat
        if let vid = inner as? VideoNode {
            vid.seekToStart(play: true)
        } else if let shader = inner as? ShaderNode {
            shader.setParam("paused", .bool(false))
        }
        updateBadge()
    }

    public func deactivate() {
        active = false
        if let vid = inner as? VideoNode {
            vid.setParam("paused", .bool(true))
        } else if let shader = inner as? ShaderNode {
            shader.setParam("paused", .bool(true))
        }
        updateBadge()
    }

    public func syncTempo(bpm newBPM: Double, currentBeat: Double) {
        bpm = max(20, newBPM)
        lastRenderBeat = currentBeat
        if beatSync, let vid = inner as? VideoNode, let dur = vid.trimmedDurationSeconds {
            let synced = ShowDeckState.beatSyncedSpeed(durationSeconds: dur, bpm: bpm, targetBeats: targetBeats)
            if abs((lastAppliedBeatSpeed ?? -1) - synced) > 0.002 {
                lastAppliedBeatSpeed = synced
                vid.setParam("speed", .float(synced))
            }
        }
        if active, sourceKind != "video", autopilot != .off, !endedNotified {
            if let sBeat = startBeat, currentBeat - sBeat >= targetBeats {
                endedNotified = true
                onEnded?()
            } else if startBeat == nil {
                startBeat = currentBeat
            }
        }
        updateBadge()
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        if !active {
            if clearedTexture == nil {
                clearedTexture = try? makeClearBlack()
            }
            outputTexture = clearedTexture
            return
        }
        if beatSync, let vid = inner as? VideoNode, let dur = vid.trimmedDurationSeconds {
            let synced = ShowDeckState.beatSyncedSpeed(durationSeconds: dur, bpm: bpm, targetBeats: targetBeats)
            if abs((lastAppliedBeatSpeed ?? -1) - synced) > 0.002 {
                lastAppliedBeatSpeed = synced
                vid.setParam("speed", .float(synced))
            }
        }
        inner.render(commandBuffer)
        outputTexture = inner.outputTexture
    }

    private func makeClearBlack() throws -> MTLTexture {
        let t = try context.makeTarget(width: 2, height: 2)
        let bytes: [UInt8] = [0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255]
        t.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: bytes, bytesPerRow: 8)
        return t
    }

    private func updateBadge() {
        var parts: [String] = []
        if quantize != .free { parts.append(quantize.label) }
        if beatSync { parts.append("Sync \(Int(clampingRounded: targetBeats, to: 1...64))b") }
        if autopilot != .off { parts.append("Auto: \(autopilot.label)") }
        statusBadge = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var paramSpecs: [ParamSpec] {
        let clipSpecs = [
            ParamSpec("active", .bool, "whether this clip is active", group: "Clip"),
            ParamSpec("quantize", .choice(LaunchQuantization.allCases.map(\.label)), "clock quantization boundary", group: "Clip"),
            ParamSpec("autopilot", .choice(ClipAutopilot.allCases.map(\.label)), "next clip action on end", group: "Clip"),
            ParamSpec("beat_sync", .bool, "scale playback speed to match BPM over target beats", group: "Clip"),
            ParamSpec("beats", .number(1...64), "target beat count for beat sync / non-video autopilot", group: "Clip", step: 1),
        ]
        return clipSpecs + inner.paramSpecs
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("active", .bool(let on)):
            if on { retrigger(currentBeat: lastRenderBeat ?? 0) } else { deactivate() }
        case ("quantize", .string(let s)):
            if let q = LaunchQuantization.from(name: s) { quantize = q; updateBadge() }
        case ("autopilot", .string(let s)):
            if let a = ClipAutopilot.from(name: s) { autopilot = a; updateBadge() }
        case ("beat_sync", .bool(let on)):
            beatSync = on
            if !on { lastAppliedBeatSpeed = nil }
            updateBadge()
        case ("beats", .float(let b)):
            targetBeats = max(1, b)
            lastAppliedBeatSpeed = nil
            updateBadge()
        default:
            inner.setParam(name, value)
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "active": return .bool(active)
        case "quantize": return .string(quantize.label)
        case "autopilot": return .string(autopilot.label)
        case "beat_sync": return .bool(beatSync)
        case "beats": return .float(targetBeats)
        default: return inner.paramValue(name)
        }
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        switch name {
        case "active": .bool(true)
        case "quantize": .string(LaunchQuantization.bar1.label)
        case "autopilot": .string(ClipAutopilot.off.label)
        case "beat_sync": .bool(false)
        case "beats": .float(8.0)
        default: (inner as? DefaultValueProviding)?.defaultValue(name)
        }
    }
}
