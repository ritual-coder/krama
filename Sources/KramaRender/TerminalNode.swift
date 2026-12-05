import KramaCore
import KramaTerminal
import Metal

/// A terminal session drawn into a texture, like any other node's output.
@MainActor
public final class TerminalNode: CanvasNode {
    public let id: NodeID
    public let session: TerminalSession
    public private(set) var outputTexture: MTLTexture?
    // A new colour (a theme change) redraws the terminal at once, not at the next resize.
    public var foreground = SIMD4<Float>(0.86, 0.86, 0.86, 1) { didSet { if foreground != oldValue { needsRender = true } } }
    public var background = SIMD4<Float>(0.06, 0.08, 0.10, 1) { didSet { if background != oldValue { needsRender = true } } }
    public var selectionBackground = SIMD4<Float>(0.22, 0.36, 0.60, 1) { didSet { if selectionBackground != oldValue { needsRender = true } } }
    /// Text an input method is still composing (a pending accent, CJK candidates). Drawn
    /// underlined at the cursor; it is not part of the terminal's screen.
    public var preedit = "" { didSet { if preedit != oldValue { needsRender = true } } }
    /// True when the screen changed since the last `render`.
    public private(set) var needsRender = true

    private let context: RenderContext
    private var atlas: GlyphAtlas
    private let pipeline: MTLRenderPipelineState
    private var instances: MTLBuffer?

    private struct CellInstance { var pos: SIMD2<Float>; var uv: SIMD2<Float>; var fg: SIMD4<Float>; var bg: SIMD4<Float>; var span: SIMD4<Float> }
    private struct CellUniforms { var grid: SIMD2<Float>; var cellUV: SIMD2<Float> }

    public init(id: NodeID, session: TerminalSession, context: RenderContext, atlas: GlyphAtlas) throws {
        self.id = id; self.session = session; self.context = context; self.atlas = atlas
        pipeline = try context.pipeline(vertex: "cellVS", fragment: "cellFS", blend: false)
        session.onChange = { [weak self] in self?.needsRender = true }
        session.cellPixelSize = (atlas.cellWidth, atlas.cellHeight)
        try allocate()
    }

    /// Fit the grid to a pixel area: the session is resized to the whole cells that fit.
    public func setPixelSize(width: Int, height: Int) throws {
        let cols = max(2, width / atlas.cellWidth), rows = max(1, height / atlas.cellHeight)
        guard cols != session.cols || rows != session.rows else { return }
        session.resize(cols: cols, rows: rows, cellWidth: atlas.cellWidth, cellHeight: atlas.cellHeight)
        try allocate()
    }

    /// Switch to another font (a new glyph atlas). The caller then sets the pixel size, so
    /// the grid is refit to the new cell size.
    public func setAtlas(_ new: GlyphAtlas) throws {
        atlas = new
        session.cellPixelSize = (new.cellWidth, new.cellHeight)
        try allocate()
    }

    private func allocate() throws {
        outputTexture = try context.makeTarget(width: session.cols * atlas.cellWidth, height: session.rows * atlas.cellHeight)
        instances = context.device.makeBuffer(length: MemoryLayout<CellInstance>.stride * session.cols * session.rows)
        needsRender = true
    }

    private func color(_ c: TerminalColor) -> SIMD4<Float> {
        SIMD4(Float(c.r) / 255, Float(c.g) / 255, Float(c.b) / 255, 1)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender, let target = outputTexture, let instances else { return }
        needsRender = false
        var grid = session.grid()
        if !preedit.isEmpty, let cursor = grid.cursor {
            var x = cursor.x
            for ch in preedit {
                // shortcut: anything outside ASCII is assumed to be two cells wide, which is
                // right for CJK and wrong for accented Latin letters still being composed.
                let width = ch.isASCII ? 1 : 2
                guard x + width <= grid.cols else { break }
                grid.cells[cursor.y * grid.cols + x] = TerminalCell(text: String(ch), style: .underline, width: width)
                if width == 2 { grid.cells[cursor.y * grid.cols + x + 1] = TerminalCell(width: 0) }
                x += width
            }
            grid.cursor = x < grid.cols ? (x, cursor.y) : nil
        }
        let capacity = instances.length / MemoryLayout<CellInstance>.stride
        let cells = instances.contents().bindMemory(to: CellInstance.self, capacity: capacity)
        let side = Float(atlas.side)
        var count = 0
        for y in 0..<grid.rows {
            for x in 0..<grid.cols where count < capacity {
                let cell = grid[x, y]
                if cell.width == 0 { continue }  // covered by the wide character to its left
                var fg = cell.foreground.map(color) ?? foreground
                var bg = cell.background.map(color) ?? background
                let isCursor = grid.cursor.map { $0.x == x && $0.y == y } ?? false
                if cell.selected { bg = selectionBackground }
                if cell.inverse != isCursor { swap(&fg, &bg) }  // inverse under the cursor shows normal
                if cell.style.contains(.faint) { fg = (fg + bg) / 2 }
                if cell.style.contains(.invisible) { fg = bg }
                let o = atlas.origin(for: cell.text, style: cell.style, wide: cell.width == 2)
                cells[count] = CellInstance(pos: SIMD2(Float(x), Float(y)),
                                            uv: SIMD2(Float(o.x) / side, Float(o.y) / side), fg: fg, bg: bg,
                                            span: SIMD4(Float(cell.width), 0, 0, 0))
                count += 1
            }
        }
        atlas.uploadIfNeeded()

        var uniforms = CellUniforms(grid: SIMD2(Float(session.cols), Float(session.rows)),
                                    cellUV: SIMD2(Float(atlas.cellWidth) / side, Float(atlas.cellHeight) / side))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(background.x), green: Double(background.y),
                                                            blue: Double(background.z), alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(instances, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CellUniforms>.stride, index: 1)
        encoder.setFragmentTexture(atlas.texture, index: 0)
        if count > 0 { encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count) }
        encoder.endEncoding()
    }
}
