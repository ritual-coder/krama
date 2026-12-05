import AppKit
import CoreGraphics
import Foundation
import KramaCore
import Metal

/// Live oscilloscope / bar-spread GPU tile for Signal & Data nodes (`Phase 7.3`), so any
/// signal, spread, data-table, HTTP, or Pd node also produces an `outputTexture` preview.
@MainActor
public final class SignalTileNode: CanvasNode {
    public let id: NodeID
    public let kind: String
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true

    public var currentValue: Double = 0 {
        didSet {
            history.append(min(max(currentValue, 0), 1))
            if history.count > 64 { history.removeFirst(history.count - 64) }
            needsRender = true
        }
    }
    public var spreadValues: [Double] = [] { didSet { needsRender = true } }
    public var subtitle: String = "" { didSet { needsRender = true } }
    public var accentColor: KramaCore.RGBColor = KramaCore.RGBColor(hex: "#39FF14")! { didSet { needsRender = true } }
    public var backgroundColor: KramaCore.RGBColor = KramaCore.RGBColor(hex: "#0D1117")! { didSet { needsRender = true } }

    private let context: RenderContext
    private var history: [Double] = Array(repeating: 0, count: 64)
    private let width = 320
    private let height = 180
    private var pixelBuffer: [UInt8]
    private var lastRenderTime: CFTimeInterval = 0

    public init(id: NodeID, kind: String, context: RenderContext) {
        self.id = id
        self.kind = kind
        self.context = context
        self.pixelBuffer = [UInt8](repeating: 0, count: 320 * 180 * 4)
        self.outputTexture = try? context.makeTarget(width: width, height: height)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender else { return }
        let now = CACurrentMediaTime()
        // Cap software scope tile redraws to ~24 Hz (first frame renders immediately).
        if lastRenderTime > 0 && (now - lastRenderTime) < 0.04 { return }
        lastRenderTime = now
        needsRender = false
        if outputTexture == nil { outputTexture = try? context.makeTarget(width: width, height: height) }
        guard let tex = outputTexture else { return }

        let bpr = width * 4
        if pixelBuffer.count != bpr * height { pixelBuffer = [UInt8](repeating: 0, count: bpr * height) }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bg = backgroundColor
        let accent = accentColor
        let kindCopy = kind
        let spreadCopy = spreadValues
        let histCopy = history
        let w = width, h = height

        pixelBuffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: bpr, space: cs,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                  ) else { return }

            ctx.setFillColor(CGColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            // Subtle grid lines
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
            ctx.setLineWidth(1)
            for step in [0.25, 0.5, 0.75] {
                let y = CGFloat(step) * CGFloat(h - 32) + 16
                ctx.move(to: CGPoint(x: 12, y: y))
                ctx.addLine(to: CGPoint(x: CGFloat(w - 12), y: y))
                ctx.strokePath()
            }

            if !spreadCopy.isEmpty && kindCopy == "spread" {
                let count = spreadCopy.count
                let barW = max(2, CGFloat(w - 28) / CGFloat(max(1, count)))
                ctx.setFillColor(CGColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.9))
                for (i, v) in spreadCopy.enumerated() {
                    let bh = CGFloat(min(max(v, 0), 1)) * CGFloat(h - 44)
                    ctx.fill(CGRect(x: 14 + CGFloat(i) * barW, y: 16, width: max(1.5, barW - 2), height: max(2, bh)))
                }
            } else if histCopy.count >= 2 {
                ctx.setStrokeColor(CGColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 1))
                ctx.setLineWidth(2.2)
                for (i, v) in histCopy.enumerated() {
                    let x = 14 + CGFloat(i) / CGFloat(histCopy.count - 1) * CGFloat(w - 28)
                    let y = 18 + CGFloat(min(max(v, 0), 1)) * CGFloat(h - 48)
                    if i == 0 { ctx.move(to: CGPoint(x: x, y: y)) } else { ctx.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.strokePath()
            }

            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        }
    }
}
