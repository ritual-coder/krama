import AppKit
import CoreGraphics
import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

private let build = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")

@MainActor @Test func markdownBecomesStyledText() throws {
    let md = """
        # Title
        Some **bold** and *italic* and `code`.

        - first item
        - second item

        ```
        let x = 1
        ```
        > a quote
        """
    let text = MarkdownText.attributed(md, fontSize: 14, monoFont: .monospacedSystemFont(ofSize: 13, weight: .regular), color: .white)
    let s = text.string
    #expect(s.hasPrefix("Title\n"))
    #expect(s.contains("Some bold and italic and code.\n"))     // markers removed, line ended
    #expect(s.contains("•\tfirst item\n•\tsecond item\n"))
    #expect(s.contains("let x = 1\n"))
    #expect(s.contains("│ a quote"))
    func font(at needle: String) -> NSFont? {
        let r = (s as NSString).range(of: needle)
        return r.location == NSNotFound ? nil : text.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont
    }
    let body = try #require(font(at: "Some"))
    #expect(try #require(font(at: "Title")).pointSize > body.pointSize * 1.5)
    #expect(try #require(font(at: "bold")).fontDescriptor.symbolicTraits.contains(.bold))
    #expect(try #require(font(at: "italic")).fontDescriptor.symbolicTraits.contains(.italic))
    #expect(try #require(font(at: "code.")).isFixedPitch)
    #expect(try #require(font(at: "let x")).isFixedPitch)
}

/// A three-page PDF: page n is filled with a different colour, so pages can be told apart.
func makeTestPDF(at url: URL) throws {
    var box = CGRect(x: 0, y: 0, width: 300, height: 400)
    guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { throw RenderError(description: "no PDF context") }
    for (r, g, b) in [(1.0, 0.0, 0.0), (0.0, 0.6, 0.0), (0.0, 0.0, 1.0)] {
        pdf.beginPDFPage(nil)
        pdf.setFillColor(red: r, green: g, blue: b, alpha: 1)
        pdf.fill(box.insetBy(dx: 20, dy: 20))
        pdf.endPDFPage()
    }
    pdf.closePDF()
}

@MainActor @Test func documentsRenderScrollAndPage() throws {
    let context = try RenderContext()
    let style = DocumentNode.Style(foreground: RGBColor(hex: "#FFFFFF")!, background: RGBColor(hex: "#000000")!, monoFont: "Menlo", fontSize: 13)
    func centre(_ node: DocumentNode) throws -> [Int] {
        let cb = try #require(context.queue.makeCommandBuffer())
        node.render(cb); cb.commit(); cb.waitUntilCompleted()
        let t = try #require(node.outputTexture)
        var p = [UInt8](repeating: 0, count: 4)
        t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(t.width / 2, t.height / 2, 1, 1), mipmapLevel: 0)
        return p.map(Int.init)  // b, g, r, a
    }

    let pdfURL = build.appendingPathComponent("test-doc.pdf")
    try makeTestPDF(at: pdfURL)
    let pdf = try DocumentNode(id: NodeID(), url: pdfURL, kind: .pdf, context: context, style: style)
    pdf.setPixelSize(width: 600, height: 800, scale: 2)  // one page fills the view
    #expect(pdf.paramValue("page") == .float(1))
    var c = try centre(pdf)
    #expect(c[2] > 200 && c[1] < 60)                        // page 1 is red
    pdf.setParam("page", .float(3))
    #expect(pdf.paramValue("page") == .float(3))
    c = try centre(pdf)
    #expect(c[0] > 200 && c[2] < 60)                        // page 3 is blue
    pdf.scroll(by: -10_000)                                 // back to the top
    #expect(pdf.paramValue("page") == .float(1))

    let txtURL = build.appendingPathComponent("test-doc.txt")
    try (1...200).map { "line \($0)" }.joined(separator: "\n").write(to: txtURL, atomically: true, encoding: .utf8)
    let txt = try DocumentNode(id: NodeID(), url: txtURL, kind: .text, context: context, style: style)
    txt.setPixelSize(width: 400, height: 300, scale: 2)
    let cb = try #require(context.queue.makeCommandBuffer())
    txt.render(cb); cb.commit(); cb.waitUntilCompleted()
    #expect(!txt.needsRender)
    txt.scroll(by: 50)
    #expect(txt.needsRender)                                // scrolling redraws
    txt.scroll(by: -10_000)
    txt.scroll(by: -10)
    #expect(txt.paramValue("zoom") == .float(1))
}
