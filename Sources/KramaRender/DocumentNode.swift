import AppKit
import CoreText
import KramaCore
import Metal
import PDFKit

/// Text, Markdown and PDF files shown in a pane, scrollable. The visible part is drawn on
/// the CPU into a texture the size of the pane, again whenever it scrolls, zooms or resizes:
/// a document only changes when you act on it, so this is not a per-frame cost.
///
/// shortcut: a text or Markdown file is laid out whole, and only its first 2 MB is read;
/// fine for notes and READMEs, slow for huge logs. Lay out lazily when that matters.
@MainActor
public final class DocumentNode: CanvasNode {
    public enum Kind: String { case text, markdown, pdf }
    public static let kinds: [String: Kind] = ["txt": .text, "text": .text, "log": .text,
                                               "md": .markdown, "markdown": .markdown, "pdf": .pdf]

    public let id: NodeID
    public let url: URL
    public let kind: Kind
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true

    /// How the document is coloured and which font plain text uses (the theme's).
    public struct Style: Equatable {
        public var foreground: KramaCore.RGBColor, background: KramaCore.RGBColor
        public var monoFont: String, fontSize: Double
        public init(foreground: KramaCore.RGBColor, background: KramaCore.RGBColor, monoFont: String, fontSize: Double) {
            self.foreground = foreground; self.background = background; self.monoFont = monoFont; self.fontSize = fontSize
        }
    }

    private let context: RenderContext
    private var text: String?
    private let pdf: PDFDocument?
    private var style: Style
    private var pixels = CGSize(width: 1200, height: 1600)
    private var scale: CGFloat = 2
    private var zoom: CGFloat = 1
    /// Distance scrolled from the top, in points of the zoomed-out document.
    private var scroll: CGFloat = 0
    private let margin: CGFloat = 16
    /// Room above the first line for the pane's name tag.
    private let topMargin: CGFloat = 40
    private var layout: (width: CGFloat, height: CGFloat, frame: CTFrame?)?

    public init(id: NodeID, url: URL, kind: Kind, context: RenderContext, style: Style) throws {
        self.id = id; self.url = url; self.kind = kind; self.context = context; self.style = style
        if kind == .pdf {
            guard let document = PDFDocument(url: url), document.pageCount > 0 else {
                throw RenderError(description: "cannot read PDF \(url.lastPathComponent)")
            }
            pdf = document; text = nil
        } else {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 2 << 20) ?? Data()
            text = String(decoding: data, as: UTF8.self)
            pdf = nil
        }
    }

    // MARK: Settings

    public var paramSpecs: [ParamSpec] {
        var specs = [ParamSpec("zoom", .number(0.5...3), "text and page size, 1 is normal", group: "Document")]
        if let pdf { specs.append(ParamSpec("page", .number(1...Double(pdf.pageCount)), "jump to this page", group: "Document", step: 1)) }
        return specs
    }

    public func updateText(_ newText: String) {
        guard kind != .pdf else { return }
        text = newText
        layout = nil
        needsRender = true
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("zoom", .float(let v)): zoom = CGFloat(v); layout = nil; needsRender = true
        case ("page", .float(let v)): scrollToPage(Int(v)); needsRender = true
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "zoom": return .float(Double(zoom))
        case "page": return pdf == nil ? nil : .float(Double(pageAtTop))
        default: return nil
        }
    }

    public func setStyle(_ new: Style) {
        guard new != style else { return }
        style = new; layout = nil; needsRender = true
    }

    /// Fit the view to a pane: drawn at its pixel size, so text is sharp.
    public func setPixelSize(width: Int, height: Int, scale: CGFloat) {
        let size = CGSize(width: max(1, width), height: max(1, height))
        guard size != pixels || scale != self.scale else { return }
        if size.width != pixels.width || scale != self.scale { layout = nil }
        pixels = size; self.scale = scale; needsRender = true
    }

    /// Scroll by points; negative moves towards the top.
    public func scroll(by points: CGFloat) {
        let old = scroll
        scroll = min(max(0, scroll + points / zoom), maxScroll)
        if scroll != old { needsRender = true }
    }

    // MARK: Layout

    private var viewWidth: CGFloat { pixels.width / scale / zoom }   // in document points
    private var viewHeight: CGFloat { pixels.height / scale / zoom }
    private var maxScroll: CGFloat { max(0, currentLayout().height - viewHeight) }

    private func currentLayout() -> (width: CGFloat, height: CGFloat, frame: CTFrame?) {
        if let layout, layout.width == viewWidth { return layout }
        let width = viewWidth
        var result: (width: CGFloat, height: CGFloat, frame: CTFrame?)
        if let pdf {
            let pageWidth = width - 2 * margin
            var height = topMargin
            for i in 0..<pdf.pageCount {
                if let page = pdf.page(at: i) { height += pageSize(page, width: pageWidth).height + margin }
            }
            result = (width, height, nil)
        } else {
            let string = attributedText()
            let setter = CTFramesetterCreateWithAttributedString(string)
            let textWidth = max(10, width - 2 * margin)
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                                                                   CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil)
            let height = ceil(fit.height) + margin + topMargin
            let path = CGPath(rect: CGRect(x: margin, y: margin, width: textWidth, height: height - margin - topMargin), transform: nil)
            result = (width, height, CTFramesetterCreateFrame(setter, CFRange(), path, nil))
        }
        layout = result
        scroll = min(scroll, max(0, result.height - viewHeight))
        return result
    }

    private func attributedText() -> NSAttributedString {
        let fg = NSColor(srgbRed: style.foreground.r, green: style.foreground.g, blue: style.foreground.b, alpha: 1)
        let mono = NSFont(name: style.monoFont, size: style.fontSize) ?? .monospacedSystemFont(ofSize: style.fontSize, weight: .regular)
        switch kind {
        case .markdown: return MarkdownText.attributed(text ?? "", fontSize: max(13, style.fontSize + 1), monoFont: mono, color: fg)
        default: return NSAttributedString(string: text ?? "", attributes: [.font: mono, .foregroundColor: fg])
        }
    }

    private func pageSize(_ page: PDFPage, width: CGFloat) -> CGSize {
        var box = page.bounds(for: .mediaBox).size
        if page.rotation % 180 != 0 { box = CGSize(width: box.height, height: box.width) }
        return CGSize(width: width, height: box.height * width / max(box.width, 1))
    }

    /// Top of each page, measured down from the top of the document.
    private var pageTops: [CGFloat] {
        guard let pdf else { return [] }
        var tops: [CGFloat] = [], y = topMargin
        for i in 0..<pdf.pageCount {
            tops.append(y)
            if let page = pdf.page(at: i) { y += pageSize(page, width: viewWidth - 2 * margin).height + margin }
        }
        return tops
    }

    private var pageAtTop: Int { (pageTops.lastIndex { $0 <= scroll + viewHeight / 3 } ?? 0) + 1 }

    private func scrollToPage(_ number: Int) {
        let tops = pageTops
        guard !tops.isEmpty else { return }
        scroll = min(max(0, tops[min(max(number, 1), tops.count) - 1] - topMargin), maxScroll)  // page top just below the tag
    }

    public func setLiveText(_ newText: String) {
        guard kind != .pdf else { return }
        text = newText
        layout = nil
        needsRender = true
    }

    public func reloadFile() {
        guard kind != .pdf,
              let data = try? Data(contentsOf: url),
              data.count <= 2 * 1024 * 1024,
              let loaded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return }
        text = loaded
        layout = nil
        needsRender = true
    }

    // MARK: Drawing

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender else { return }
        needsRender = false
        let w = Int(pixels.width), h = Int(pixels.height)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info), let data = ctx.data else { return }
        let bg = style.background
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let doc = currentLayout()
        // Document points, y up, with the bottom of the view at y = 0.
        ctx.scaleBy(x: scale * zoom, y: scale * zoom)
        ctx.translateBy(x: 0, y: -(doc.height - scroll - viewHeight))
        if let frame = doc.frame {
            CTFrameDraw(frame, ctx)
        } else if let pdf {
            let tops = pageTops, viewTop = scroll, viewBottom = scroll + viewHeight
            for (i, top) in tops.enumerated() {
                guard let page = pdf.page(at: i) else { continue }
                let size = pageSize(page, width: viewWidth - 2 * margin)
                guard top < viewBottom, top + size.height > viewTop else { continue }  // only visible pages
                let rect = CGRect(x: margin, y: doc.height - top - size.height, width: size.width, height: size.height)
                ctx.saveGState()
                ctx.setFillColor(gray: 1, alpha: 1)  // pages are printed on white
                ctx.fill(rect)
                ctx.translateBy(x: rect.minX, y: rect.minY)
                let box = page.bounds(for: .mediaBox)
                let s = size.width / (page.rotation % 180 != 0 ? box.height : box.width)
                ctx.scaleBy(x: s, y: s)
                page.draw(with: .mediaBox, to: ctx)
                ctx.restoreGState()
            }
        }

        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        outputTexture?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
    }
}

/// Markdown to styled text: headings, paragraphs, lists, quotes, code blocks and rules,
/// with bold, italic, code, strikethrough and links inside lines (macOS's own parser).
///
/// shortcut: tables, images and nested lists show as plain text.
public enum MarkdownText {
    public static func attributed(_ markdown: String, fontSize: CGFloat, monoFont: NSFont, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: fontSize)
        let dim = color.withAlphaComponent(0.65)
        let code = NSFont(descriptor: monoFont.fontDescriptor, size: fontSize * 0.92) ?? monoFont
        var inCode = false

        func paragraph(indent: CGFloat = 0, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = fontSize * 0.45
            p.paragraphSpacingBefore = spacingBefore
            p.headIndent = indent
            p.firstLineHeadIndent = indent > 0 ? indent - fontSize : 0
            p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            return p
        }
        func append(_ text: String, font: NSFont, color: NSColor, style: NSParagraphStyle) {
            out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        func appendInline(_ line: String, font: NSFont, color: NSColor, style: NSParagraphStyle) {
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            guard let parsed = try? AttributedString(markdown: line, options: options) else {
                return append(line, font: font, color: color, style: style)
            }
            for run in parsed.runs {
                let piece = String(parsed[run.range].characters)
                var f = font, attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style]
                let intent = run.inlinePresentationIntent ?? []
                if intent.contains(.code) { f = NSFont(descriptor: code.fontDescriptor, size: font.pointSize * 0.92) ?? code }
                if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if run.link != nil { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                attributes[.font] = f
                out.append(NSAttributedString(string: piece, attributes: attributes))
            }
        }

        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if inCode { append(raw + "\n", font: code, color: dim, style: paragraph(indent: fontSize)); continue }
            if line.isEmpty { continue }

            if let hashes = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"), line[hashes] == " " {
                let level = line.distance(from: line.startIndex, to: hashes)
                if level <= 6 {
                    let size = fontSize * [2.0, 1.6, 1.35, 1.2, 1.1, 1.0][level - 1]
                    let font = NSFontManager.shared.convert(NSFont.systemFont(ofSize: size), toHaveTrait: .boldFontMask)
                    appendInline(String(line[line.index(after: hashes)...]), font: font, color: color, style: paragraph(spacingBefore: size * 0.6))
                    out.append(NSAttributedString(string: "\n"))
                    continue
                }
            }
            if ["---", "***", "___"].contains(line) {
                append(String(repeating: "─", count: 40) + "\n", font: body, color: dim, style: paragraph())
                continue
            }
            if line.hasPrefix("> ") {
                let italic = NSFontManager.shared.convert(body, toHaveTrait: .italicFontMask)
                appendInline("│ " + line.dropFirst(2), font: italic, color: dim, style: paragraph(indent: fontSize))
                out.append(NSAttributedString(string: "\n"))
                continue
            }
            let indent = fontSize * 1.6
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                append("•\t", font: body, color: color, style: paragraph(indent: indent))
                appendInline(String(line.dropFirst(2)), font: body, color: color, style: paragraph(indent: indent))
                out.append(NSAttributedString(string: "\n"))
                continue
            }
            if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
               line[line.index(after: dot)...].hasPrefix(" ") {
                append(String(line[...dot]) + "\t", font: body, color: color, style: paragraph(indent: indent))
                appendInline(String(line[line.index(dot, offsetBy: 2)...]), font: body, color: color, style: paragraph(indent: indent))
                out.append(NSAttributedString(string: "\n"))
                continue
            }
            appendInline(line, font: body, color: color, style: paragraph())
            out.append(NSAttributedString(string: "\n"))
        }
        return out
    }
}
