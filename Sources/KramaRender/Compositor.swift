import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Metal

/// Colour changes applied as a node is drawn. The default changes nothing.
public struct ColorAdjust: Equatable {
    public var brightness: Float = 0     // -1...1
    public var contrast: Float = 1       // 0...2
    public var saturation: Float = 1     // 0 grey ... 2
    public var hueDegrees: Float = 0     // -180...180
    public var invert = false
    public var tint = SIMD3<Float>(1, 1, 1)
    public var tintAlpha: Float = 1
    public init() {}
}

/// Where a node's output goes on the canvas this frame.
public struct Placement {
    public var texture: MTLTexture
    /// In canvas units 0...1, origin top-left.
    public var rect: CGRect
    public var alpha: Float
    /// Syphon and other bottom-left-origin sources need this.
    public var flipY: Bool
    public var mirror = false
    public var upsideDown = false
    /// Clockwise, 0...3.
    public var quarterTurns = 0
    public var adjust = ColorAdjust()
    /// Nothing is drawn outside this rectangle (canvas units), e.g. a picture filling its pane.
    public var clip: CGRect?
    /// Use the texture's own alpha when compositing onto the canvas. Off for opaque media
    /// whose alpha is often meaningless (shader output, video).
    public var transparent = false
    /// Set when `transparent` is true and the texture stores straight (unpremultiplied) RGBA.
    public var straightAlpha = false

    public init(texture: MTLTexture, rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1), alpha: Float = 1, flipY: Bool = false) {
        self.texture = texture; self.rect = rect; self.alpha = alpha; self.flipY = flipY
    }
}

/// Matches `QuadUniforms` in the shader source.
struct QuadUniforms {
    var rect: SIMD4<Float>, tint: SIMD4<Float>, tone: SIMD4<Float>, flags: SIMD4<Float>, turns: SIMD4<Float>

    /// The whole target, unchanged: for nodes that draw their own output with quadVS.
    static let plain = QuadUniforms(rect: SIMD4(0, 0, 1, 1), tint: SIMD4(1, 1, 1, 1), tone: SIMD4(0, 1, 1, 0),
                                    flags: SIMD4(1, 0, 0, 0), turns: SIMD4(0, 0, 0, 0))
}

/// Draws node outputs as quads onto a target, back to front.
@MainActor
public final class Compositor {
    private let pipeline: MTLRenderPipelineState

    public init(context: RenderContext) throws {
        pipeline = try context.pipeline(vertex: "quadVS", fragment: "quadFS", blend: true)
    }

    public func draw(_ placements: [Placement], into target: MTLTexture, clear: MTLClearColor, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clear
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        let width = target.width, height = target.height
        for p in placements {
            if let clip = p.clip {
                let x = max(0, Int((clip.minX * CGFloat(width)).rounded())), y = max(0, Int((clip.minY * CGFloat(height)).rounded()))
                let w = min(width - x, Int((clip.width * CGFloat(width)).rounded())), h = min(height - y, Int((clip.height * CGFloat(height)).rounded()))
                guard w > 0, h > 0 else { continue }
                encoder.setScissorRect(MTLScissorRect(x: x, y: y, width: w, height: h))
            } else {
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))
            }
            let a = p.adjust
            var u = QuadUniforms(rect: SIMD4(Float(p.rect.minX), Float(p.rect.minY), Float(p.rect.width), Float(p.rect.height)),
                                 tint: SIMD4(a.tint, a.tintAlpha),
                                 tone: SIMD4(a.brightness, a.contrast, a.saturation, a.hueDegrees * .pi / 180),
                                 flags: SIMD4(p.alpha, p.flipY ? 1 : 0, p.mirror ? 1 : 0, a.invert ? 1 : 0),
                                 turns: SIMD4(Float(p.quarterTurns & 3), p.upsideDown ? 1 : 0, p.transparent ? 1 : 0, p.straightAlpha ? 1 : 0))
            encoder.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            encoder.setFragmentTexture(p.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
    }
}

/// A name tag: light text on a dark opaque box, drawn once when a node is created (a
/// one-time upload, not a per-frame copy). With no background the text stands alone on a
/// clear texture, with a thin outline in `shadow` (the theme's background colour) hugging each
/// letter so it stays readable over any picture. Not a blurred shadow: on bright pictures a
/// blur merges into a dark block behind the text. `centered` puts the ink itself in the middle,
/// not the text line: for symbols (– □ ✕), which sit at different heights on a line.
@MainActor
public func makeLabelTexture(_ text: String, context: RenderContext, scale: CGFloat,
                             background: (r: CGFloat, g: CGFloat, b: CGFloat)? = (0.06, 0.08, 0.10),
                             textColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.92, 0.92, 0.92),
                             underline: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil,
                             shadow: (r: CGFloat, g: CGFloat, b: CGFloat) = (0, 0, 0),
                             centered: Bool = false) throws -> MTLTexture {
    let font = CTFontCreateUIFontForLanguage(.system, 12 * scale, nil) ?? CTFontCreateWithName("Menlo" as CFString, 12 * scale, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(
        string: text, attributes: [.font: font, .foregroundColor: NSColor(srgbRed: textColor.r, green: textColor.g, blue: textColor.b, alpha: 1)]))
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    let pad = 6 * scale
    // Centred symbols take the height of the font itself: one drawn from a fallback font (✕)
    // would otherwise get its own height, and sit higher or lower beside the others.
    let lineHeight = centered ? CTFontGetAscent(font) + CTFontGetDescent(font) : ascent + descent
    let w = max(1, Int((textWidth + 2 * pad).rounded(.up))), h = max(1, Int((lineHeight + pad).rounded(.up)))
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue  // BGRA in memory
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info), let pixels = ctx.data
    else { throw RenderError(description: "could not draw label") }
    if let background {
        ctx.setFillColor(red: background.r, green: background.g, blue: background.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    }
    var origin = CGPoint(x: pad, y: pad / 2 + descent)
    if centered {
        let ink = CTLineGetImageBounds(line, ctx)
        origin = CGPoint(x: ((CGFloat(w) - ink.width) / 2 - ink.minX).rounded(), y: ((CGFloat(h) - ink.height) / 2 - ink.minY).rounded())
    }
    ctx.textPosition = origin
    if background == nil {  // the outline first: stroke only (a positive width), then the letters over it
        let outline = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .strokeWidth: 12, .strokeColor: NSColor(srgbRed: shadow.r, green: shadow.g, blue: shadow.b, alpha: 0.85)]))
        CTLineDraw(outline, ctx)
        ctx.textPosition = origin
    }
    CTLineDraw(line, ctx)
    if let underline {  // under the text, the width of the text
        ctx.setFillColor(red: underline.r, green: underline.g, blue: underline.b, alpha: 1)
        ctx.fill(CGRect(x: pad, y: pad / 2 - scale, width: textWidth, height: 2 * scale))
    }
    let texture = try context.makeTarget(width: w, height: h)
    texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
    return texture
}

/// A 1x1 texture of one colour, for lines and borders drawn as quads.
@MainActor
public func makeColorTexture(_ color: (r: Double, g: Double, b: Double), alpha: Double = 1, context: RenderContext) throws -> MTLTexture {
    let texture = try context.makeTarget(width: 1, height: 1)
    func byte(_ v: Double) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
    let a = min(max(alpha, 0), 1)
    var pixel: [UInt8] = [byte(color.b * a), byte(color.g * a), byte(color.r * a), byte(a)]  // premultiplied BGRA
    texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
    return texture
}

/// Draws a pane title tag with an optional category colour dot, kind badge pill, and
/// dark-glass background (used for Header Bar tags in 3A and Floating Pills in 3B).
@MainActor
public func makePaneBadgeTexture(
    _ text: String,
    kindBadge: String? = nil,
    dotColor: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil,
    background: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? = nil,
    borderColor: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? = nil,
    textColor: (r: CGFloat, g: CGFloat, b: CGFloat),
    badgeColor: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil,
    cornerRadius: CGFloat = 4,
    context: RenderContext,
    scale: CGFloat
) throws -> MTLTexture {
    let titleFont = CTFontCreateUIFontForLanguage(.system, 11.5 * scale, nil) ?? CTFontCreateWithName("Menlo" as CFString, 11.5 * scale, nil)
    let titleLine = CTLineCreateWithAttributedString(NSAttributedString(
        string: text,
        attributes: [.font: titleFont, .foregroundColor: NSColor(srgbRed: textColor.r, green: textColor.g, blue: textColor.b, alpha: 1)]))
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let titleW = CGFloat(CTLineGetTypographicBounds(titleLine, &ascent, &descent, &leading))
    let dotDiameter = dotColor != nil ? 6.0 * scale : 0
    let dotGap = dotColor != nil ? 6.0 * scale : 0

    var badgeLine: CTLine?
    var badgeTextW: CGFloat = 0
    let badgePadX = 4.0 * scale
    let badgeGap = (kindBadge != nil && !(kindBadge?.isEmpty ?? true)) ? 6.0 * scale : 0
    if let kindBadge, !kindBadge.isEmpty {
        let badgeFont = CTFontCreateWithName("Menlo-Bold" as CFString, 8.5 * scale, nil)
        let bc = badgeColor ?? textColor
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: kindBadge,
            attributes: [.font: badgeFont, .foregroundColor: NSColor(srgbRed: bc.r, green: bc.g, blue: bc.b, alpha: 1)]))
        var bAsc: CGFloat = 0, bDesc: CGFloat = 0, bLead: CGFloat = 0
        badgeTextW = CGFloat(CTLineGetTypographicBounds(line, &bAsc, &bDesc, &bLead))
        badgeLine = line
    }

    let padX = (background != nil ? 7.0 : 4.0) * scale
    let padY = (background != nil ? 5.0 : 4.0) * scale
    let badgeBoxW = badgeLine != nil ? badgeTextW + 2 * badgePadX : 0
    let contentW = dotDiameter + dotGap + titleW + badgeGap + badgeBoxW
    let lineH = max(ascent + descent, 13 * scale)
    let w = max(1, Int((contentW + 2 * padX).rounded(.up)))
    let h = max(1, Int((lineH + padY).rounded(.up)))
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info), let pixels = ctx.data
    else { throw RenderError(description: "could not draw pane badge") }

    let r = CGRect(x: 0.5, y: 0.5, width: CGFloat(w) - 1, height: CGFloat(h) - 1)
    let radius = cornerRadius * scale
    if let bg = background {
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: bg.a)
        ctx.fillPath()
    }
    if let border = borderColor {
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(red: border.r, green: border.g, blue: border.b, alpha: border.a)
        ctx.setLineWidth(max(1, scale))
        ctx.strokePath()
    }

    var x = padX
    if let dotColor {
        let dy = (CGFloat(h) - dotDiameter) / 2
        ctx.setFillColor(red: dotColor.r, green: dotColor.g, blue: dotColor.b, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: x, y: dy, width: dotDiameter, height: dotDiameter))
        x += dotDiameter + dotGap
    }

    let textY = ((CGFloat(h) - (ascent - descent)) / 2).rounded()
    ctx.textPosition = CGPoint(x: x, y: textY)
    CTLineDraw(titleLine, ctx)
    x += titleW + badgeGap

    if let badgeLine {
        let bc = badgeColor ?? textColor
        let boxH = 12.5 * scale
        let boxY = ((CGFloat(h) - boxH) / 2).rounded()
        let boxRect = CGRect(x: x, y: boxY, width: badgeBoxW, height: boxH)
        let pill = CGPath(roundedRect: boxRect, cornerWidth: 2.5 * scale, cornerHeight: 2.5 * scale, transform: nil)
        ctx.addPath(pill)
        ctx.setFillColor(red: bc.r, green: bc.g, blue: bc.b, alpha: 0.16)
        ctx.fillPath()
        ctx.addPath(pill)
        ctx.setStrokeColor(red: bc.r, green: bc.g, blue: bc.b, alpha: 0.40)
        ctx.setLineWidth(max(0.75, 0.5 * scale))
        ctx.strokePath()
        ctx.textPosition = CGPoint(x: x + badgePadX, y: boxY + 3.0 * scale)
        CTLineDraw(badgeLine, ctx)
    }

    let texture = try context.makeTarget(width: w, height: h)
    texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
    return texture
}

/// Draws a dark-glass rounded container pill (e.g. behind floating window buttons in 3B mode).
@MainActor
public func makePillBoxTexture(
    width: CGFloat,
    height: CGFloat,
    cornerRadius: CGFloat = 4,
    fill: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat),
    border: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat),
    context: RenderContext,
    scale: CGFloat
) throws -> MTLTexture {
    let w = max(1, Int(width.rounded(.up)))
    let h = max(1, Int(height.rounded(.up)))
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info), let pixels = ctx.data
    else { throw RenderError(description: "could not draw pill box") }
    let rect = CGRect(x: 0.5, y: 0.5, width: CGFloat(w) - 1, height: CGFloat(h) - 1)
    let radius = cornerRadius * scale
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(path)
    ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: fill.a)
    ctx.fillPath()
    ctx.addPath(path)
    ctx.setStrokeColor(red: border.r, green: border.g, blue: border.b, alpha: border.a)
    ctx.setLineWidth(max(1, scale))
    ctx.strokePath()
    let texture = try context.makeTarget(width: w, height: h)
    texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
    return texture
}

/// Save a BGRA8 shared-storage texture as a PNG. A CPU readback: for tests, debugging and
/// (later) agent frame capture, never for the render path.
public func writePNG(_ texture: MTLTexture, to url: URL) throws {
    try pngData(texture).write(to: url)
}

/// A BGRA8 shared-storage texture as PNG bytes, scaled down so its longer side is at most
/// `maxSide` pixels (0: full size). A CPU readback, as `writePNG`: for agents' screenshots and
/// tests, never the render path.
public func pngData(_ texture: MTLTexture, maxSide: Int = 0) throws -> Data {
    let w = texture.width, h = texture.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    if texture.pixelFormat == .rgba16Float {
        var halfs = [Float16](repeating: 0, count: w * h * 4)
        texture.getBytes(&halfs, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        for i in 0..<(w * h) {
            let r = UInt8((min(max(Float(halfs[i * 4 + 0]), 0), 1) * 255).rounded())
            let g = UInt8((min(max(Float(halfs[i * 4 + 1]), 0), 1) * 255).rounded())
            let b = UInt8((min(max(Float(halfs[i * 4 + 2]), 0), 1) * 255).rounded())
            let a = UInt8((min(max(Float(halfs[i * 4 + 3]), 0), 1) * 255).rounded())
            bytes[i * 4 + 0] = b
            bytes[i * 4 + 1] = g
            bytes[i * 4 + 2] = r
            bytes[i * 4 + 3] = a
        }
    } else {
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    }
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    guard var image = bytes.withUnsafeMutableBytes({ raw -> CGImage? in
        guard let base = raw.baseAddress,
              let context = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return nil }
        return context.makeImage()
    }) else { throw RenderError(description: "could not read the picture") }
    let scale = maxSide > 0 ? min(1, Double(maxSide) / Double(max(w, h))) : 1
    if scale < 1 {
        let sw = max(1, Int((Double(w) * scale).rounded())), sh = max(1, Int((Double(h) * scale).rounded()))
        guard let small = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { throw RenderError(description: "could not scale the picture") }
        small.interpolationQuality = .high
        small.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        guard let scaled = small.makeImage() else { throw RenderError(description: "could not scale the picture") }
        image = scaled
    }
    let out = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil)
    else { throw RenderError(description: "could not encode the picture") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw RenderError(description: "could not encode the picture") }
    return out as Data
}
