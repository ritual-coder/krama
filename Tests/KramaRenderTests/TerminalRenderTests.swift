import Foundation
import KramaCore
import KramaTerminal
import Metal
import Testing
@testable import KramaRender

private let buildFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")

/// Pixel (b, g, r, a) at x, y of a BGRA8 texture.
private func pixel(_ t: MTLTexture, _ x: Int, _ y: Int) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 4)
    t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return p
}

@MainActor @Test func terminalRendersIntoATextureAndComposites() throws {
    let home = buildFolder.appendingPathComponent("test-home").path
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    let session = try TerminalSession(
        cols: 40, rows: 6, command: ["/bin/zsh", "-f"],
        environment: ["HOME": home, "ZDOTDIR": home, "TERM": "xterm-256color", "PS1": "$ ", "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
        directory: home)
    session.pumpUntilQuiet()
    // A full row of solid blue background, then text.
    // Row 2: four underlined blanks, a gap, then a wide character at columns 6-7.
    session.send(text: "clear; printf '\\033[44m%40s\\033[0m\\nKrama ok\\n\\033[4m    \\033[0m  \\346\\227\\245\\n' ''\r")
    session.pumpUntilQuiet()

    let context = try RenderContext()
    let atlas = try GlyphAtlas(device: context.device, fontName: "Menlo", pointSize: 14, scale: 2)
    let node = try TerminalNode(id: NodeID(), session: session, context: context, atlas: atlas)
    let canvas = try context.makeTarget(width: 800, height: 400)
    let compositor = try Compositor(context: context)

    let cb = try #require(context.queue.makeCommandBuffer())
    #expect(node.needsRender)
    node.render(cb)
    #expect(!node.needsRender)  // nothing changed since: the next frame skips the terminal pass
    let terminal = try #require(node.outputTexture)
    // Terminal on the left half of a red canvas.
    compositor.draw([Placement(texture: terminal, rect: CGRect(x: 0, y: 0, width: 0.5, height: 1))],
                    into: canvas, clear: MTLClearColor(red: 1, green: 0, blue: 0, alpha: 1), commandBuffer: cb)
    cb.commit(); cb.waitUntilCompleted()
    #expect(cb.error == nil)

    #expect(terminal.width == 40 * atlas.cellWidth && terminal.height == 6 * atlas.cellHeight)
    // Row 0 is the blue bar. The library's palette blue is a pale blue, so the check is
    // "bright, and clearly bluer than red". Row 5 is empty: the default background.
    let bar = pixel(terminal, terminal.width / 2, atlas.cellHeight / 2)
    #expect(bar[0] > 150 && bar[0] > bar[2] + 30)
    let empty = pixel(terminal, terminal.width / 2, terminal.height - atlas.cellHeight / 2)
    #expect(empty[0] < 60 && empty[1] < 60 && empty[2] < 60)
    // "Krama ok" on row 1 puts light glyph pixels there; the same span of the empty row has none.
    func lightPixels(row: Int) -> Int {
        let y0 = row * atlas.cellHeight
        return (0..<(8 * atlas.cellWidth)).reduce(0) { n, x in
            n + (y0..<(y0 + atlas.cellHeight)).filter { pixel(terminal, x, $0)[1] > 150 }.count
        }
    }
    #expect(lightPixels(row: 1) > 200)
    #expect(lightPixels(row: 5) == 0)
    // Light pixels within columns [from, to) of a row.
    func light(row: Int, from: Int, to: Int) -> Int {
        let y0 = row * atlas.cellHeight
        return ((from * atlas.cellWidth)..<(to * atlas.cellWidth)).reduce(0) { n, x in
            n + (y0..<(y0 + atlas.cellHeight)).filter { pixel(terminal, x, $0)[1] > 150 }.count
        }
    }
    #expect(light(row: 2, from: 0, to: 4) > 4 * atlas.cellWidth / 2)   // the underline, on blank cells
    #expect(light(row: 2, from: 4, to: 6) == 0)                       // the gap stays empty
    #expect(light(row: 2, from: 6, to: 7) > 20)                       // left half of the wide glyph
    #expect(light(row: 2, from: 7, to: 8) > 20)                       // right half: not clipped to one cell
    // Canvas: right half is still the red clear colour, left half is not.
    #expect(pixel(canvas, 700, 200) == [0, 0, 255, 255])
    #expect(pixel(canvas, 100, 390) != [0, 0, 255, 255])

    try writePNG(canvas, to: buildFolder.appendingPathComponent("test-canvas.png"))

    // Last, as it redraws the terminal in other colours.
    for change in [{ node.foreground = SIMD4(1, 0, 0, 1) }, { node.background = SIMD4(1, 1, 1, 1) }, { node.selectionBackground = SIMD4(0, 1, 0, 1) }] {
        let cb = try #require(context.queue.makeCommandBuffer())
        node.render(cb); cb.commit()
        change()
        #expect(node.needsRender)  // a theme change redraws the terminal, with no resize needed
    }
}

@MainActor @Test func labelsCarryTheirText() throws {
    let context = try RenderContext()
    let short = try makeLabelTexture("a.mov", context: context, scale: 2)
    let long = try makeLabelTexture("a much longer file name.mov", context: context, scale: 2)
    #expect(long.width > short.width * 3 && long.height == short.height)
    #expect(pixel(short, 0, 0)[1] < 40)                                     // corner: the dark box
    let lit = (0..<long.width).filter { pixel(long, $0, long.height / 2)[1] > 150 }.count
    #expect(lit > 20)                                                       // the text is drawn
}

/// The ink's middle row: where the drawn pixels (any alpha) sit, top and bottom averaged.
private func inkMiddle(_ t: MTLTexture) -> Double {
    let rows = (0..<t.height).filter { y in (0..<t.width).contains { pixel(t, $0, y)[3] > 40 } }
    return Double((rows.first ?? 0) + (rows.last ?? 0)) / 2
}

@MainActor @Test func cornerSymbolsSitLevel() throws {
    let context = try RenderContext()
    let symbols = try ["–", "□", "✕"].map { try makeLabelTexture($0, context: context, scale: 2, background: nil, centered: true) }
    let middles = symbols.map(inkMiddle)
    #expect(middles.max()! - middles.min()! <= 1.5)  // level with each other
    #expect(abs(middles[0] - Double(symbols[0].height) / 2) <= 1.5)  // and in the middle of their texture
}
