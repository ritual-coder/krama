import AppKit
import CoreText
import KramaTerminal
import Metal

/// Glyphs rasterized by CoreText into one R8 texture, each in a cell-sized slot (two slots
/// for a wide character). Bold and italic use the font's own faces; underline and
/// strikethrough are drawn into the slot. The texture is uploaded only when a new glyph
/// appears, never per frame.
///
/// shortcut: the atlas stores coverage only, so colour emoji draw in the text colour.
/// Add a second BGRA atlas for colour glyphs when that matters. One underline kind:
/// double, curly, dotted and dashed all draw as a single line.
@MainActor
public final class GlyphAtlas {
    public let cellWidth: Int
    public let cellHeight: Int
    let texture: MTLTexture
    let side = 2048

    private let fonts: [CTFont]  // indexed by bold (1) + italic (2)
    private let descent: CGFloat
    private let xHeight: CGFloat
    private let context: CGContext
    private struct Key: Hashable { var text: String; var style: UInt8; var wide: Bool }
    private var slots: [Key: Int] = [:]
    private var nextSlot = 1  // slot 0 stays empty
    private var dirty = true

    /// - Parameter scale: backing scale of the display (2 on Retina), so glyphs are sharp.
    public init(device: MTLDevice, fontName: String, pointSize: CGFloat, scale: CGFloat) throws {
        let regular = CTFontCreateWithName(fontName as CFString, pointSize * scale, nil)
        func face(_ traits: CTFontSymbolicTraits) -> CTFont {
            CTFontCreateCopyWithSymbolicTraits(regular, 0, nil, traits, traits) ?? regular
        }
        fonts = [regular, face(.traitBold), face(.traitItalic), face([.traitBold, .traitItalic])]

        var glyph = CGGlyph(0), m: UniChar = 77  // "M"
        CTFontGetGlyphsForCharacters(regular, &m, &glyph, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(regular, .horizontal, &glyph, &advance, 1)
        descent = CTFontGetDescent(regular)
        xHeight = CTFontGetXHeight(regular)
        cellWidth = max(1, Int(advance.width.rounded(.up)))
        cellHeight = max(1, Int((CTFontGetAscent(regular) + descent + CTFontGetLeading(regular)).rounded(.up)))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: side, height: side, mipmapped: false)
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let tex = device.makeTexture(descriptor: descriptor)
        else { throw RenderError(description: "glyph atlas allocation failed") }
        context = ctx; texture = tex
    }

    /// Top-left pixel of the slot holding this grapheme in this style, rasterizing it on
    /// first use. When the atlas is full, unseen glyphs draw as blank.
    func origin(for text: String, style: TerminalStyle = [], wide: Bool = false) -> (x: Int, y: Int) {
        let drawn = style.intersection([.bold, .italic, .underline, .strikethrough])
        let decorated = !drawn.intersection([.underline, .strikethrough]).isEmpty
        if (text.isEmpty || text == " ") && !decorated { return (0, 0) }  // nothing to draw

        let perRow = side / cellWidth
        let key = Key(text: text, style: drawn.rawValue, wide: wide)
        var slot = slots[key]
        if slot == nil {
            let span = wide ? 2 : 1
            if nextSlot % perRow + span > perRow { nextSlot += 1 }  // a wide glyph must not wrap rows
            if nextSlot + span <= perRow * (side / cellHeight) {
                slot = nextSlot; nextSlot += span; slots[key] = slot
                rasterize(text, drawn, slot: slot!, span: span, perRow: perRow)
            }
        }
        let s = slot ?? 0
        return ((s % perRow) * cellWidth, (s / perRow) * cellHeight)
    }

    private func rasterize(_ text: String, _ style: TerminalStyle, slot: Int, span: Int, perRow: Int) {
        let x = CGFloat((slot % perRow) * cellWidth), top = (slot / perRow) * cellHeight
        // CoreGraphics counts y upward; slot rows are counted from the top of the texture.
        let bottom = CGFloat(side - top - cellHeight)
        let width = CGFloat(cellWidth * span)
        let font = fonts[(style.contains(.bold) ? 1 : 0) + (style.contains(.italic) ? 2 : 0)]
        context.saveGState()
        context.clip(to: CGRect(x: x, y: bottom, width: width, height: CGFloat(cellHeight)))
        if !text.isEmpty {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: text, attributes: [.font: font, .foregroundColor: NSColor.white]))
            context.textPosition = CGPoint(x: x, y: bottom + descent)
            CTLineDraw(line, context)
        }
        let thickness = max(1, CGFloat(cellHeight) / 16)
        context.setFillColor(gray: 1, alpha: 1)
        if style.contains(.underline) {
            context.fill(CGRect(x: x, y: bottom + max(0, descent - thickness * 2), width: width, height: thickness))
        }
        if style.contains(.strikethrough) {
            context.fill(CGRect(x: x, y: bottom + descent + xHeight / 2, width: width, height: thickness))
        }
        context.restoreGState()
        dirty = true
    }

    func uploadIfNeeded() {
        guard dirty, let data = context.data else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: data, bytesPerRow: side)
        dirty = false
    }
}
