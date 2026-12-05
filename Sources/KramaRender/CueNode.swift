import AppKit
import CoreGraphics
import CoreText
import Foundation
import KramaCore
import Metal

/// Live Cue Stack controller & visual status tile (`KRAMA_SPEC.md` Phase 6.3).
/// Draws the cue stack, active crossfade progress, and conditional Bus follow triggers onto a Metal texture.
@MainActor
public final class CueNode: CanvasNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var pixels = (width: 640, height: 360)
    private var dirty = true

    private var cueNumber: Int = 1
    private var defaultFade: Double = 1.0
    private var autoFollow = false
    private var followDelay: Double = 4.0
    private var triggerThreshold: Double = 0.5
    private var displayState = CueStackState()

    /// Invoked when the `cue` setting is edited externally (`Inspector`, `krm edit`, or Bus patch).
    public var onSelectCue: ((Int, Double) -> Void)?

    public init(id: NodeID, context: RenderContext, width: Int = 640, height: Int = 360) {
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

    public func updateDisplay(stack: CueStackState) {
        guard stack != displayState else { return }
        displayState = stack
        if let cur = stack.currentIndex, stack.cues.indices.contains(cur) {
            cueNumber = stack.cues[cur].number
            defaultFade = stack.cues[cur].fadeSeconds
        }
        updateBadge()
        dirty = true
    }

    private func updateBadge() {
        if let tr = displayState.activeTransition, displayState.cues.indices.contains(tr.toCueIndex) {
            let pct = Int((tr.progress * 100).rounded())
            statusBadge = "Fading → #\(displayState.cues[tr.toCueIndex].number) (\(pct)%)"
        } else if let cur = displayState.currentIndex, displayState.cues.indices.contains(cur) {
            let c = displayState.cues[cur]
            statusBadge = "Cue #\(c.number) · \(c.name)"
        } else {
            statusBadge = displayState.cues.isEmpty ? "no cues recorded" : "\(displayState.cues.count) cues ready"
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("cue", .number(1...100), "active cue number", group: "Cue", step: 1),
            ParamSpec("fade", .number(0...30), "default crossfade duration in seconds", group: "Cue"),
            ParamSpec("auto_follow", .bool, "automatically advance to the next cue", group: "Cue"),
            ParamSpec("follow_delay", .number(0...60), "seconds after fade before auto-follow", group: "Cue"),
            ParamSpec("trigger_threshold", .number(0...1), "threshold for conditional Bus follow trigger", group: "Cue"),
        ]
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("cue", .float(let v)):
            let n = max(1, Int(v.rounded()))
            if n != cueNumber {
                cueNumber = n
                onSelectCue?(n, defaultFade)
                dirty = true
            }
        case ("fade", .float(let v)):
            defaultFade = min(max(v, 0), 30)
            dirty = true
        case ("auto_follow", .bool(let b)):
            autoFollow = b
            dirty = true
        case ("follow_delay", .float(let v)):
            followDelay = min(max(v, 0), 60)
            dirty = true
        case ("trigger_threshold", .float(let v)):
            triggerThreshold = min(max(v, 0), 1)
            dirty = true
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "cue": return .float(Double(cueNumber))
        case "fade": return .float(defaultFade)
        case "auto_follow": return .bool(autoFollow)
        case "follow_delay": return .float(followDelay)
        case "trigger_threshold": return .float(triggerThreshold)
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
        ctx.setFillColor(red: 0.055, green: 0.065, blue: 0.085, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let pad: CGFloat = 18
        let topY = CGFloat(h) - pad

        // Header strip
        let titleFont = CTFontCreateUIFontForLanguage(.system, 14, nil) ?? CTFontCreateWithName("Menlo-Bold" as CFString, 14, nil)
        let bodyFont = CTFontCreateUIFontForLanguage(.system, 12, nil) ?? CTFontCreateWithName("Menlo" as CFString, 12, nil)
        let smallFont = CTFontCreateWithName("Menlo" as CFString, 10.5, nil)

        drawText("CUE STACK", at: CGPoint(x: pad, y: topY - 16), font: titleFont,
                 color: NSColor(srgbRed: 0.55, green: 0.80, blue: 1.0, alpha: 1), in: ctx)

        if let tr = displayState.activeTransition, displayState.cues.indices.contains(tr.toCueIndex) {
            let cue = displayState.cues[tr.toCueIndex]
            let barW = CGFloat(w) - pad * 2
            let barRect = CGRect(x: pad, y: topY - 40, width: barW, height: 8)
            ctx.setFillColor(red: 0.14, green: 0.17, blue: 0.22, alpha: 1)
            ctx.fill(barRect)
            ctx.setFillColor(red: 0.25, green: 0.78, blue: 0.96, alpha: 1)
            ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * CGFloat(tr.progress), height: barRect.height))
            drawText("Fading to #\(cue.number) \(cue.name) · \(Int((tr.progress * 100).rounded()))%",
                     at: CGPoint(x: pad + 110, y: topY - 16), font: smallFont,
                     color: NSColor(srgbRed: 0.25, green: 0.78, blue: 0.96, alpha: 1), in: ctx)
        } else if let cur = displayState.currentIndex, displayState.cues.indices.contains(cur) {
            let cue = displayState.cues[cur]
            drawText("Active: #\(cue.number) \(cue.name)",
                     at: CGPoint(x: pad + 110, y: topY - 16), font: smallFont,
                     color: NSColor(srgbRed: 0.35, green: 0.90, blue: 0.65, alpha: 1), in: ctx)
        }

        // Divider
        ctx.setFillColor(red: 0.20, green: 0.24, blue: 0.32, alpha: 1)
        ctx.fill(CGRect(x: pad, y: topY - 50, width: CGFloat(w) - pad * 2, height: 1))

        if displayState.cues.isEmpty {
            drawText("No cues yet. Capture looks in Show Deck or run: krm cue capture",
                     at: CGPoint(x: pad, y: topY - 82), font: bodyFont,
                     color: NSColor(srgbRed: 0.60, green: 0.65, blue: 0.75, alpha: 1), in: ctx)
        } else {
            var y = topY - 78
            for (idx, cue) in displayState.cues.enumerated() where y > pad {
                let isCurrent = displayState.currentIndex == idx
                let rowRect = CGRect(x: pad, y: y - 8, width: CGFloat(w) - pad * 2, height: 28)
                if isCurrent {
                    ctx.setFillColor(red: 0.14, green: 0.24, blue: 0.32, alpha: 1)
                    ctx.fill(rowRect)
                }
                let marker = isCurrent ? "▶" : " "
                let fadeText = String(format: "%.1fs", cue.fadeSeconds)
                var meta: [String] = ["\(cue.targets.count)p", fadeText]
                if let col = cue.deckColumn { meta.append("C\(col + 1)") }
                if let delay = cue.autoFollowSeconds { meta.append(String(format: "⏱ %.1fs", delay)) }
                if let trig = cue.followTrigger { meta.append("⚡ \(trig.address) \(trig.op.label) \(String(format: "%.2f", trig.threshold))") }
                let line = "\(marker) #\(cue.number)  \(cue.name)   [\(meta.joined(separator: " · "))]"
                let col = isCurrent
                    ? NSColor(srgbRed: 0.94, green: 0.97, blue: 1.0, alpha: 1)
                    : NSColor(srgbRed: 0.70, green: 0.74, blue: 0.82, alpha: 1)
                drawText(line, at: CGPoint(x: pad + 8, y: y), font: bodyFont, color: col, in: ctx)
                y -= 34
            }
        }

        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        outputTexture?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
    }

    private func drawText(_ string: String, at point: CGPoint, font: CTFont, color: NSColor, in ctx: CGContext) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: color,
        ]))
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }
}
