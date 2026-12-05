import AppKit
import CoreGraphics
import CoreText
import Foundation
import KramaCore
import Metal

/// Live Timeline controller & visual curve overview tile (`KRAMA_SPEC.md` Phase 11.1).
/// Draws multi-track Bezier automation lanes, keyframes, Bus trigger wait gates, and the
/// live playhead onto a Metal texture so it can live on the Canvas/Patchbay alongside shaders & cues.
@MainActor
public final class TimelineNode: CanvasNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var pixels = (width: 720, height: 360)
    private var dirty = true

    private var displayState = TimelineState()

    /// Callbacks wired by `CanvasView` so editing `TimelineNode` params controls the live timeline.
    public var onSetPlaying: ((Bool) -> Void)?
    public var onSetLoop: ((Bool) -> Void)?
    public var onSeek: ((Double) -> Void)?
    public var onSetDuration: ((Double) -> Void)?
    public var onSetSpeed: ((Double) -> Void)?
    public var onReleaseWait: (() -> Void)?
    public var onSetRecording: ((Bool) -> Void)?

    public init(id: NodeID, context: RenderContext, width: Int = 720, height: Int = 360) {
        self.id = id
        self.context = context
        self.pixels = (max(64, width), max(64, height))
        updateBadge()
    }

    public var needsRender: Bool { dirty || outputTexture == nil }

    public func setPixelSize(width: Int, height: Int) {
        let next = (max(64, width), max(64, height))
        guard next != pixels else { return }
        pixels = next
        dirty = true
    }

    public func updateDisplay(state: TimelineState) {
        // Ignore pure bus-sample map churn unless visual fields changed
        let visualSame =
            displayState.duration == state.duration
            && abs(displayState.playhead - state.playhead) < 1e-4
            && displayState.isPlaying == state.isPlaying
            && displayState.isRecording == state.isRecording
            && displayState.loop == state.loop
            && displayState.speed == state.speed
            && displayState.waitingTriggerID == state.waitingTriggerID
            && displayState.tracks == state.tracks
            && displayState.triggers == state.triggers
        guard !visualSame else { return }
        displayState = state
        updateBadge()
        dirty = true
    }

    private func updateBadge() {
        if displayState.isRecording {
            let timeStr = String(format: "%.1fs/%.0fs", displayState.playhead, displayState.duration)
            statusBadge = "● REC \(timeStr) · \(displayState.tracks.count)T"
        } else if let wait = displayState.activeWaitingTrigger {
            statusBadge = "WAIT · \(wait.name) (\(wait.condition.address))"
        } else {
            let stateIcon = displayState.isPlaying ? "▶" : "⏸"
            let timeStr = String(format: "%.1fs/%.0fs", displayState.playhead, displayState.duration)
            statusBadge = "\(stateIcon) \(timeStr) · \(displayState.tracks.count)T"
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("playing", .bool, "Play or pause the timeline", group: "Timeline"),
            ParamSpec("recording", .bool, "Record live parameter gestures into Bezier keyframes", group: "Timeline"),
            ParamSpec("loop", .bool, "Loop back to 0s at end of timeline", group: "Timeline"),
            ParamSpec("position", .number(0...max(1.0, displayState.duration)), "Playhead position in seconds", group: "Timeline", step: 0.05),
            ParamSpec("duration", .number(1...3600), "Total timeline length in seconds", group: "Timeline", step: 1.0),
            ParamSpec("speed", .number(0.1...4.0), "Playback speed multiplier", group: "Timeline", step: 0.05),
            ParamSpec("release_wait", .bool, "Manually release an active Bus trigger wait gate", group: "Timeline"),
        ]
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("playing", .bool(let b)):
            displayState.isPlaying = b
            onSetPlaying?(b)
            updateBadge()
            dirty = true
        case ("recording", .bool(let b)):
            if b { displayState.startRecording(startPlayback: true) }
            else { _ = displayState.stopRecording(simplify: true) }
            onSetRecording?(b)
            updateBadge()
            dirty = true
        case ("loop", .bool(let b)):
            displayState.loop = b
            onSetLoop?(b)
            dirty = true
        case ("position", .float(let v)):
            let clamped = v.finiteOr(0).clampedFinite(to: 0...max(1.0, displayState.duration))
            displayState.seek(to: clamped)
            onSeek?(clamped)
            updateBadge()
            dirty = true
        case ("duration", .float(let v)):
            let clamped = v.finiteOr(32.0).clampedFinite(to: 1.0...3600.0)
            displayState.duration = clamped
            onSetDuration?(clamped)
            updateBadge()
            dirty = true
        case ("speed", .float(let v)):
            let clamped = v.finiteOr(1.0).clampedFinite(to: 0.1...4.0)
            displayState.speed = clamped
            onSetSpeed?(clamped)
            dirty = true
        case ("release_wait", .bool(let b)) where b:
            _ = displayState.releaseWait()
            onReleaseWait?()
            updateBadge()
            dirty = true
        default:
            break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "playing": return .bool(displayState.isPlaying)
        case "recording": return .bool(displayState.isRecording)
        case "loop": return .bool(displayState.loop)
        case "position": return .float(displayState.playhead)
        case "duration": return .float(displayState.duration)
        case "speed": return .float(displayState.speed)
        case "release_wait": return .bool(false)
        default: return nil
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender else { return }
        dirty = false

        let w = pixels.width, h = pixels.height
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info),
              let data = ctx.data
        else { return }

        // Background
        ctx.setFillColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let pad: CGFloat = 16
        let headerH: CGFloat = 34
        let labelColW: CGFloat = min(140, CGFloat(w) * 0.24)
        let laneX = pad + labelColW
        let laneW = max(60, CGFloat(w) - laneX - pad)
        let topY = CGFloat(h) - pad

        let titleFont = CTFontCreateUIFontForLanguage(.system, 13, nil) ?? CTFontCreateWithName("Menlo-Bold" as CFString, 13, nil)
        let smallFont = CTFontCreateWithName("Menlo" as CFString, 10, nil)

        // Header text
        drawText("TIMELINE", at: CGPoint(x: pad, y: topY - 15), font: titleFont,
                 color: NSColor(srgbRed: 0.45, green: 0.80, blue: 1.0, alpha: 1), in: ctx)

        let statusText: String
        let statusColor: NSColor
        if displayState.isRecording {
            statusText = String(format: "● REC (%@)  %.2fs / %.1fs  ·  %d pts",
                                displayState.recordMode.label, displayState.playhead, displayState.duration, displayState.activeTakeSampleCount)
            statusColor = NSColor(srgbRed: 1.0, green: 0.34, blue: 0.34, alpha: 1)
        } else if let wait = displayState.activeWaitingTrigger {
            statusText = "WAITING: \(wait.name) (\(wait.condition.address) \(wait.condition.op.label) \(String(format: "%.2f", wait.condition.threshold)))"
            statusColor = NSColor(srgbRed: 1.0, green: 0.72, blue: 0.24, alpha: 1)
        } else {
            let icon = displayState.isPlaying ? "PLAYING" : "PAUSED"
            statusText = String(format: "%@  %.2fs / %.1fs  ·  %d tracks  ·  %d gates",
                                icon, displayState.playhead, displayState.duration, displayState.tracks.count, displayState.triggers.count)
            statusColor = displayState.isPlaying
                ? NSColor(srgbRed: 0.30, green: 0.88, blue: 0.65, alpha: 1)
                : NSColor(srgbRed: 0.65, green: 0.70, blue: 0.78, alpha: 1)
        }
        drawText(statusText, at: CGPoint(x: laneX, y: topY - 14), font: smallFont, color: statusColor, in: ctx)

        // Header divider
        let lanesTop = topY - headerH
        ctx.setFillColor(red: 0.18, green: 0.22, blue: 0.28, alpha: 1)
        ctx.fill(CGRect(x: pad, y: lanesTop, width: CGFloat(w) - pad * 2, height: 1))

        let lanesBottom = pad
        let lanesH = max(40, lanesTop - lanesBottom - 6)
        let dur = max(0.001, displayState.duration)

        // Subtle vertical time grid
        let gridSteps = 8
        ctx.setStrokeColor(red: 0.14, green: 0.17, blue: 0.22, alpha: 1)
        ctx.setLineWidth(1)
        for s in 0...gridSteps {
            let x = laneX + laneW * CGFloat(s) / CGFloat(gridSteps)
            ctx.move(to: CGPoint(x: x, y: lanesBottom))
            ctx.addLine(to: CGPoint(x: x, y: lanesTop - 4))
        }
        ctx.strokePath()

        // Draw tracks (up to 6 visible in the node tile)
        let visibleTracks = Array(displayState.tracks.prefix(6))
        if visibleTracks.isEmpty {
            drawText("Open Show Deck → Timeline to add Bezier tracks & Bus triggers",
                     at: CGPoint(x: laneX + 8, y: lanesBottom + lanesH * 0.5),
                     font: smallFont,
                     color: NSColor(srgbRed: 0.55, green: 0.60, blue: 0.68, alpha: 1),
                     in: ctx)
        } else {
            let rowH = lanesH / CGFloat(visibleTracks.count)
            for (idx, track) in visibleTracks.enumerated() {
                let rowTop = lanesTop - 4 - CGFloat(idx) * rowH
                let rowBottom = rowTop - rowH + 4
                let rowRect = CGRect(x: laneX, y: rowBottom, width: laneW, height: max(12, rowTop - rowBottom))

                // Lane background
                ctx.setFillColor(red: 0.08, green: 0.095, blue: 0.125, alpha: track.muted ? 0.45 : 0.95)
                ctx.fill(rowRect)

                let rgb = RGBColor(hex: track.colorHex) ?? RGBColor(r: 0.30, g: 0.65, b: 1.0, a: 1)
                let labelColor = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: track.muted ? 0.45 : 1.0)
                drawText(String(track.name.prefix(18)),
                         at: CGPoint(x: pad, y: rowBottom + rowRect.height * 0.5 - 4),
                         font: smallFont,
                         color: labelColor,
                         in: ctx)

                // Sample Bezier curve across lane width
                if !track.keyframes.isEmpty {
                    let samples = 96
                    let spanV = max(1e-6, track.maxValue - track.minValue)
                    ctx.setStrokeColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: track.muted ? 0.35 : 0.95)
                    ctx.setLineWidth(1.8)
                    for i in 0...samples {
                        let frac = Double(i) / Double(samples)
                        let sampleT = frac * dur
                        let val = track.evaluate(at: sampleT) ?? track.minValue
                        let normY = min(max((val - track.minValue) / spanV, 0), 1)
                        let pt = CGPoint(
                            x: rowRect.minX + rowRect.width * CGFloat(frac),
                            y: rowRect.minY + 3 + (rowRect.height - 6) * CGFloat(normY)
                        )
                        if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
                    }
                    ctx.strokePath()

                    // Keyframe diamonds
                    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: track.muted ? 0.35 : 0.95)
                    for kf in track.keyframes {
                        let frac = min(max(kf.time / dur, 0), 1)
                        let normY = min(max((kf.value - track.minValue) / spanV, 0), 1)
                        let cx = rowRect.minX + rowRect.width * CGFloat(frac)
                        let cy = rowRect.minY + 3 + (rowRect.height - 6) * CGFloat(normY)
                        ctx.fill(CGRect(x: cx - 2.5, y: cy - 2.5, width: 5, height: 5))
                    }
                }
            }
        }

        // Trigger gate markers
        for trig in displayState.triggers where trig.enabled {
            let frac = min(max(trig.time / dur, 0), 1)
            let x = laneX + laneW * CGFloat(frac)
            let isWaiting = (displayState.waitingTriggerID == trig.id)
            ctx.setStrokeColor(
                red: isWaiting ? 1.0 : 0.95,
                green: isWaiting ? 0.45 : 0.72,
                blue: 0.20,
                alpha: isWaiting ? 1.0 : 0.85
            )
            ctx.setLineWidth(isWaiting ? 2.5 : 1.5)
            ctx.move(to: CGPoint(x: x, y: lanesBottom))
            ctx.addLine(to: CGPoint(x: x, y: lanesTop - 4))
            ctx.strokePath()
        }

        // Playhead line
        let phFrac = min(max(displayState.playhead / dur, 0), 1)
        let phX = laneX + laneW * CGFloat(phFrac)
        ctx.setStrokeColor(red: 0.25, green: 0.88, blue: 1.0, alpha: 1.0)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: phX, y: lanesBottom))
        ctx.addLine(to: CGPoint(x: phX, y: lanesTop))
        ctx.strokePath()

        if outputTexture == nil || outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        outputTexture?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
    }

    private func drawText(_ text: String, at origin: CGPoint, font: CTFont, color: NSColor, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }
}
