import AppKit
import CoreGraphics
import Foundation
import KramaCore
import Metal
import simd

/// Phase 9 Step 7 technical drafting & fabrication node (`DraftNode`) in the Patchbay **Spatial**
/// category. Computes hidden-line orthographic / isometric / four-view architectural projections,
/// automatic bounding-box dimensions, crisp live preview rendering, SVG & PDF vector export,
/// G-code toolpath generation, and confirmed serial streaming.
@MainActor
public final class DraftNode: CanvasNode, GeometryInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["geometry"]

    public enum DraftView: String, CaseIterable, Sendable {
        case isometric = "Isometric"
        case front = "Front"
        case top = "Top"
        case right = "Right"
        case fourView = "Four-View Sheet"
    }

    public enum DraftUnits: String, CaseIterable, Sendable {
        case mm = "mm"
        case cm = "cm"
        case m = "m"
        case inches = "in"

        var scaleFromMeters: Double {
            switch self {
            case .mm: 1000.0
            case .cm: 100.0
            case .m: 1.0
            case .inches: 39.3701
            }
        }
    }

    public struct ProjectedSegment: Sendable {
        public var a: CGPoint
        public var b: CGPoint
        public var hidden: Bool
    }

    public static let defaultParams: [String: ParamValue] = [
        "view": .string(DraftView.isometric.rawValue),
        "show_hidden_lines": .bool(true),
        "show_dimensions": .bool(true),
        "line_weight": .float(1.4),
        "paper_color": .string("#F7F5F0FF"),
        "ink_color": .string("#141820FF"),
        "units": .string(DraftUnits.m.rawValue),
        "scale_factor": .float(1.0),
        "feed_rate": .float(1500.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var needsRender = true

    private let context: RenderContext
    private var sourceMesh: ModelSceneData
    private var sourceRevision: UInt64 = 0
    private let width = 1024
    private let height = 724 // A-series landscape drafting sheet ratio (√2:1)

    private var viewMode: DraftView = .isometric
    private var showHiddenLines: Bool = true
    private var showDimensions: Bool = true
    private var lineWeight: Double = 1.4
    private var paperColorHex: String = "#F7F5F0FF"
    private var inkColorHex: String = "#141820FF"
    private var units: DraftUnits = .m
    private var scaleFactor: Double = 1.0
    private var feedRate: Double = 1500.0

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        var spec = ProceduralMeshBuilder.Spec()
        spec.shape = .box
        spec.boxW = 1.6; spec.boxH = 1.0; spec.boxD = 0.8
        self.sourceMesh = ProceduralMeshBuilder.build(spec)
        self.outputTexture = try? context.makeTarget(width: width, height: height)
        self.statusBadge = "Draft · \(viewMode.rawValue)"
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let src = geometries["geometry"] {
            if src.revision != sourceRevision {
                sourceMesh = src.scene
                sourceRevision = src.revision
                needsRender = true
            }
        } else if sourceRevision != 0 {
            sourceRevision = 0
            var spec = ProceduralMeshBuilder.Spec()
            spec.boxW = 1.6; spec.boxH = 1.0; spec.boxD = 0.8
            sourceMesh = ProceduralMeshBuilder.build(spec)
            needsRender = true
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("view", .choice(DraftView.allCases.map(\.rawValue)),
                      "Technical projection: Isometric, Front, Top, Right, or Four-View Sheet", group: "Draft"),
            ParamSpec("show_hidden_lines", .bool, "Draw occluded back edges as dashed hidden lines", group: "Draft"),
            ParamSpec("show_dimensions", .bool, "Draw bounding-box extension lines and measurements", group: "Draft"),
            ParamSpec("line_weight", .number(0.5...4.0), "Visible contour stroke weight (pt)", group: "Draft", step: 0.1),
            ParamSpec("paper_color", .color, "Drafting sheet paper color (RGBA #RRGGBBAA)", group: "Draft"),
            ParamSpec("ink_color", .color, "Technical ink stroke color (RGBA #RRGGBBAA)", group: "Draft"),
            ParamSpec("units", .choice(DraftUnits.allCases.map(\.rawValue)), "Dimension units (mm, cm, m, in)", group: "Fabrication"),
            ParamSpec("scale_factor", .number(0.1...100.0), "Drawing / G-code physical scale multiplier", group: "Fabrication", step: 0.1),
            ParamSpec("feed_rate", .number(100...10000), "CNC / plotter G-code feed rate (mm/min)", group: "Fabrication", step: 50),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "view": .string(viewMode.rawValue)
        case "show_hidden_lines": .bool(showHiddenLines)
        case "show_dimensions": .bool(showDimensions)
        case "line_weight": .float(lineWeight)
        case "paper_color": .string(paperColorHex)
        case "ink_color": .string(inkColorHex)
        case "units": .string(units.rawValue)
        case "scale_factor": .float(scaleFactor)
        case "feed_rate": .float(feedRate)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("view", .string(let s)):
            if let v = DraftView.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                viewMode = v
                statusBadge = "Draft · \(v.rawValue)"
            }
        case ("show_hidden_lines", .bool(let b)): showHiddenLines = b
        case ("show_dimensions", .bool(let b)): showDimensions = b
        case ("line_weight", .float(let v)): lineWeight = min(max(v, 0.5), 4.0)
        case ("paper_color", .string(let s)): paperColorHex = s
        case ("ink_color", .string(let s)): inkColorHex = s
        case ("units", .string(let s)):
            if let u = DraftUnits.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { units = u }
        case ("scale_factor", .float(let v)): scaleFactor = min(max(v, 0.1), 100.0)
        case ("feed_rate", .float(let v)): feedRate = min(max(v, 100), 10000)
        default: return
        }
        needsRender = true
    }

    // MARK: - Hidden-Line Edge Projection

    private struct EdgeKey: Hashable {
        let a: UInt32
        let b: UInt32
        init(_ i0: UInt32, _ i1: UInt32) {
            self.a = min(i0, i1)
            self.b = max(i0, i1)
        }
    }

    private func viewBasis(for view: DraftView) -> (right: SIMD3<Float>, up: SIMD3<Float>, dir: SIMD3<Float>) {
        switch view {
        case .front:
            return (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1))
        case .top:
            return (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0))
        case .right:
            return (SIMD3(0, 0, -1), SIMD3(0, 1, 0), SIMD3(1, 0, 0))
        case .isometric, .fourView:
            let dir = simd_normalize(SIMD3<Float>(1, 0.85, 1))
            let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), dir))
            let up = simd_cross(dir, right)
            return (right, up, dir)
        }
    }

    public func projectEdges(for singleView: DraftView, into rect: CGRect) -> [ProjectedSegment] {
        let basis = viewBasis(for: singleView)
        let verts = sourceMesh.vertices
        let idxs = sourceMesh.indices
        guard !verts.isEmpty, idxs.count >= 3 else { return [] }

        // Classify every triangle as front-facing or back-facing relative to view direction
        var edgeFrontCount: [EdgeKey: Int] = [:]
        var edgeBackCount: [EdgeKey: Int] = [:]
        var edgeNormals: [EdgeKey: [SIMD3<Float>]] = [:]

        var i = 0
        while i + 2 < idxs.count {
            let i0 = idxs[i], i1 = idxs[i + 1], i2 = idxs[i + 2]
            let p0 = SIMD3<Float>(verts[Int(i0)].position.x, verts[Int(i0)].position.y, verts[Int(i0)].position.z)
            let p1 = SIMD3<Float>(verts[Int(i1)].position.x, verts[Int(i1)].position.y, verts[Int(i1)].position.z)
            let p2 = SIMD3<Float>(verts[Int(i2)].position.x, verts[Int(i2)].position.y, verts[Int(i2)].position.z)
            let fn = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(fn)
            let n = len > 1e-6 ? fn / len : SIMD3<Float>(0, 1, 0)
            let isFront = simd_dot(n, basis.dir) > 1e-4

            for (ea, eb) in [(i0, i1), (i1, i2), (i2, i0)] {
                let key = EdgeKey(ea, eb)
                if isFront { edgeFrontCount[key, default: 0] += 1 }
                else { edgeBackCount[key, default: 0] += 1 }
                edgeNormals[key, default: []].append(n)
            }
            i += 3
        }

        // Prefer clean feature/silhouette/boundary edges (skip flat coplanar internal diagonals)
        let featureEdges: [(EdgeKey, Bool)] = edgeNormals.compactMap { key, normals in
            let fronts = edgeFrontCount[key] ?? 0
            let backs = edgeBackCount[key] ?? 0
            let isBoundary = normals.count == 1
            let isSilhouette = fronts > 0 && backs > 0
            let isCrease: Bool = {
                guard normals.count >= 2 else { return false }
                return simd_dot(normals[0], normals[1]) < 0.96
            }()
            guard isBoundary || isSilhouette || isCrease else { return nil }
            let hidden = fronts == 0
            return (key, hidden)
        }

        // Project 3D bounding box & vertices into 2D view plane
        var min2 = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var max2 = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        var projected: [SIMD2<Float>] = []
        projected.reserveCapacity(verts.count)
        for v in verts {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            let q = SIMD2<Float>(simd_dot(p, basis.right), simd_dot(p, basis.up))
            projected.append(q)
            min2 = simd_min(min2, q)
            max2 = simd_max(max2, q)
        }

        let span = max2 - min2
        let pad: CGFloat = min(rect.width, rect.height) * 0.18
        let availW = max(1, rect.width - pad * 2)
        let availH = max(1, rect.height - pad * 2)
        let scale = min(availW / CGFloat(max(span.x, 1e-4)), availH / CGFloat(max(span.y, 1e-4)))
        let mid2 = (min2 + max2) * 0.5
        let cx = rect.midX
        let cy = rect.midY

        func toPt(_ q: SIMD2<Float>) -> CGPoint {
            CGPoint(x: cx + CGFloat(q.x - mid2.x) * scale, y: cy + CGFloat(q.y - mid2.y) * scale)
        }

        var segs: [ProjectedSegment] = []
        segs.reserveCapacity(featureEdges.count)
        for (key, hidden) in featureEdges {
            if hidden && !showHiddenLines { continue }
            segs.append(ProjectedSegment(a: toPt(projected[Int(key.a)]), b: toPt(projected[Int(key.b)]), hidden: hidden))
        }
        return segs
    }

    // MARK: - CoreGraphics Drafting Sheet Rendering (Shared by Live Preview & PDF Export)

    private func drawDraftingSheet(in cg: CGContext, size: CGSize) {
        let paper = KramaCore.RGBColor(hex: paperColorHex) ?? KramaCore.RGBColor(r: 0.97, g: 0.96, b: 0.94)
        let ink = KramaCore.RGBColor(hex: inkColorHex) ?? KramaCore.RGBColor(r: 0.08, g: 0.09, b: 0.13)

        cg.setFillColor(CGColor(srgbRed: paper.r, green: paper.g, blue: paper.b, alpha: paper.a))
        cg.fill(CGRect(origin: .zero, size: size))

        // Drafting sheet border & title block
        let margin: CGFloat = 18
        let sheetRect = CGRect(x: margin, y: margin, width: size.width - margin * 2, height: size.height - margin * 2)
        cg.setStrokeColor(CGColor(srgbRed: ink.r, green: ink.g, blue: ink.b, alpha: 0.85))
        cg.setLineWidth(1.5)
        cg.stroke(sheetRect)

        let ext = sourceMesh.maxBounds - sourceMesh.minBounds
        let uScale = units.scaleFromMeters * scaleFactor
        let dimText = String(format: "W %.2f × H %.2f × D %.2f %@",
                             Double(ext.x) * uScale, Double(ext.y) * uScale, Double(ext.z) * uScale, units.rawValue)

        let viewsToDraw: [(DraftView, CGRect, String)]
        if viewMode == .fourView {
            let hw = sheetRect.width * 0.5
            let hh = sheetRect.height * 0.5
            viewsToDraw = [
                (.top, CGRect(x: sheetRect.minX, y: sheetRect.minY + hh, width: hw, height: hh), "TOP"),
                (.isometric, CGRect(x: sheetRect.minX + hw, y: sheetRect.minY + hh, width: hw, height: hh), "ISOMETRIC"),
                (.front, CGRect(x: sheetRect.minX, y: sheetRect.minY, width: hw, height: hh), "FRONT"),
                (.right, CGRect(x: sheetRect.minX + hw, y: sheetRect.minY, width: hw, height: hh), "RIGHT"),
            ]
            cg.setLineWidth(0.75)
            cg.setStrokeColor(CGColor(srgbRed: ink.r, green: ink.g, blue: ink.b, alpha: 0.35))
            cg.move(to: CGPoint(x: sheetRect.midX, y: sheetRect.minY))
            cg.addLine(to: CGPoint(x: sheetRect.midX, y: sheetRect.maxY))
            cg.move(to: CGPoint(x: sheetRect.minX, y: sheetRect.midY))
            cg.addLine(to: CGPoint(x: sheetRect.maxX, y: sheetRect.midY))
            cg.strokePath()
        } else {
            viewsToDraw = [(viewMode, sheetRect, viewMode.rawValue.uppercased())]
        }

        for (vMode, rect, label) in viewsToDraw {
            let segs = projectEdges(for: vMode, into: rect)

            // Hidden dashed edges first
            if showHiddenLines {
                cg.saveGState()
                cg.setStrokeColor(CGColor(srgbRed: ink.r, green: ink.g, blue: ink.b, alpha: 0.35))
                cg.setLineWidth(max(0.5, CGFloat(lineWeight) * 0.65))
                cg.setLineDash(phase: 0, lengths: [5, 4])
                for s in segs where s.hidden {
                    cg.move(to: s.a); cg.addLine(to: s.b)
                }
                cg.strokePath()
                cg.restoreGState()
            }

            // Visible solid contour edges
            cg.saveGState()
            cg.setStrokeColor(CGColor(srgbRed: ink.r, green: ink.g, blue: ink.b, alpha: 0.95))
            cg.setLineWidth(CGFloat(lineWeight))
            cg.setLineCap(.round)
            for s in segs where !s.hidden {
                cg.move(to: s.a); cg.addLine(to: s.b)
            }
            cg.strokePath()
            cg.restoreGState()

            // Dimension callout lines
            if showDimensions, !segs.isEmpty {
                var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
                var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
                for s in segs {
                    minX = min(minX, min(s.a.x, s.b.x)); maxX = max(maxX, max(s.a.x, s.b.x))
                    minY = min(minY, min(s.a.y, s.b.y)); maxY = max(maxY, max(s.a.y, s.b.y))
                }
                let dimY = max(rect.minY + 18, minY - 18)
                cg.saveGState()
                cg.setStrokeColor(CGColor(srgbRed: 0.16, green: 0.44, blue: 0.78, alpha: 0.85))
                cg.setLineWidth(0.9)
                cg.move(to: CGPoint(x: minX, y: dimY)); cg.addLine(to: CGPoint(x: maxX, y: dimY))
                cg.move(to: CGPoint(x: minX, y: dimY - 5)); cg.addLine(to: CGPoint(x: minX, y: minY - 3))
                cg.move(to: CGPoint(x: maxX, y: dimY - 5)); cg.addLine(to: CGPoint(x: maxX, y: minY - 3))
                cg.strokePath()
                cg.restoreGState()
            }

            // View title label
            drawText(label, at: CGPoint(x: rect.minX + 10, y: rect.maxY - 20), ink: ink, size: 11, bold: true, in: cg)
        }

        // Bottom-right engineering title block
        let titleText = "\(sourceMesh.formatLabel.uppercased()) · \(dimText) · SCALE 1:\(String(format: "%.2g", scaleFactor))"
        drawText(titleText, at: CGPoint(x: sheetRect.minX + 10, y: sheetRect.minY + 6), ink: ink, size: 10, bold: false, in: cg)
    }

    private func drawText(_ string: String, at point: CGPoint, ink: KramaCore.RGBColor, size: CGFloat, bold: Bool, in cg: CGContext) {
        let nsColor = NSColor(srgbRed: ink.r, green: ink.g, blue: ink.b, alpha: 0.85)
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: nsColor]
        let attrStr = NSAttributedString(string: string, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = point
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    // MARK: - Live GPU Preview Upload

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender || outputTexture == nil else { return }
        needsRender = false
        if outputTexture == nil {
            outputTexture = try? context.makeTarget(width: width, height: height)
        }
        guard let dst = outputTexture else { return }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let cg = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return }
        drawDraftingSheet(in: cg, size: CGSize(width: width, height: height))

        // Flip vertical rows for Metal top-left origin
        var flipped = [UInt8](repeating: 0, count: pixels.count)
        let rowBytes = width * 4
        for y in 0..<height {
            let srcOff = (height - 1 - y) * rowBytes
            let dstOff = y * rowBytes
            flipped.replaceSubrange(dstOff..<(dstOff + rowBytes), with: pixels[srcOff..<(srcOff + rowBytes)])
        }
        dst.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: &flipped, bytesPerRow: rowBytes)
    }

    // MARK: - Vector SVG, Vector PDF, G-code Export & Confirmed Serial Streaming

    public func generateSVG() -> String {
        let rect = CGRect(x: 20, y: 20, width: Double(width - 40), height: Double(height - 40))
        let segs = projectEdges(for: viewMode == .fourView ? .isometric : viewMode, into: rect)
        let paper = (KramaCore.RGBColor(hex: paperColorHex) ?? KramaCore.RGBColor(r: 0.97, g: 0.96, b: 0.94)).hex
        let ink = (KramaCore.RGBColor(hex: inkColorHex) ?? KramaCore.RGBColor(r: 0.08, g: 0.09, b: 0.13)).hex
        var svg = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)">
          <rect width="100%" height="100%" fill="\(paper)"/>
          <g id="hidden" stroke="\(ink)" stroke-opacity="0.35" stroke-width="\(String(format: "%.2f", lineWeight * 0.65))" stroke-dasharray="5 4" fill="none">
        """
        for s in segs where s.hidden {
            svg += String(format: "\n    <line x1=\"%.2f\" y1=\"%.2f\" x2=\"%.2f\" y2=\"%.2f\"/>",
                          s.a.x, Double(height) - s.a.y, s.b.x, Double(height) - s.b.y)
        }
        svg += """

          </g>
          <g id="visible" stroke="\(ink)" stroke-width="\(String(format: "%.2f", lineWeight))" stroke-linecap="round" fill="none">
        """
        for s in segs where !s.hidden {
            svg += String(format: "\n    <line x1=\"%.2f\" y1=\"%.2f\" x2=\"%.2f\" y2=\"%.2f\"/>",
                          s.a.x, Double(height) - s.a.y, s.b.x, Double(height) - s.b.y)
        }
        svg += "\n  </g>\n</svg>\n"
        return svg
    }

    public func exportSVG(to url: URL) throws {
        try generateSVG().write(to: url, atomically: true, encoding: .utf8)
    }

    public func exportPDF(to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw RenderError(description: "failed to create vector PDF context at \(url.path)")
        }
        pdf.beginPDFPage(nil)
        drawDraftingSheet(in: pdf, size: box.size)
        pdf.endPDFPage()
        pdf.closePDF()
    }

    public func generateGCode() -> String {
        let rect = CGRect(x: 0, y: 0, width: 200.0 * scaleFactor, height: 200.0 * scaleFactor)
        let segs = projectEdges(for: viewMode == .fourView ? .top : viewMode, into: rect).filter { !$0.hidden }
        var lines: [String] = [
            "; Krama DraftNode G-code (\(sourceMesh.formatLabel))",
            "G21 ; millimeters",
            "G90 ; absolute positioning",
            "G0 Z5.000 ; pen/spindle up",
        ]
        let f = Int(feedRate.rounded())
        for s in segs {
            lines.append(String(format: "G0 X%.3f Y%.3f", s.a.x, s.a.y))
            lines.append("G1 Z0.000 F\(f)")
            lines.append(String(format: "G1 X%.3f Y%.3f F%d", s.b.x, s.b.y, f))
            lines.append("G0 Z5.000")
        }
        lines.append("G0 X0.000 Y0.000")
        lines.append("M2 ; end")
        return lines.joined(separator: "\n") + "\n"
    }

    public func exportGCode(to url: URL) throws {
        try generateGCode().write(to: url, atomically: true, encoding: .utf8)
    }

    /// Streams G-code to a serial fabrication device only when `confirm == true` (safety gate).
    public func streamGCode(
        toSerialPort path: String,
        baud: Int = 115_200,
        confirm: Bool,
        waitForOK: Bool = true,
        ackTimeout: TimeInterval = 120.0,
        resetDelay: TimeInterval = 2.0
    ) throws -> Int {
        let payload = generateGCode()
        return try Self.streamGCodeLines(
            payload,
            toSerialPort: path,
            baud: baud,
            confirm: confirm,
            waitForOK: waitForOK,
            ackTimeout: ackTimeout,
            resetDelay: resetDelay
        )
    }

    /// Opens a `/dev/cu.*` or `/dev/tty.*` serial device non-blocking in raw mode at `baud`,
    /// waits for Arduino/GRBL DTR reset (`resetDelay`, default 2s) and flushes stale boot bytes,
    /// then streams G-code line-by-line (waiting for GRBL-style `"ok"` acknowledgements by default).
    /// Safe to run off the main thread in a `Task.detached`.
    public nonisolated static func streamGCodeLines(
        _ gcode: String,
        toSerialPort path: String,
        baud: Int = 115_200,
        confirm: Bool,
        waitForOK: Bool = true,
        ackTimeout: TimeInterval = 120.0,
        resetDelay: TimeInterval = 2.0
    ) throws -> Int {
        guard confirm else {
            throw RenderError(description: "serial streaming blocked: explicit user confirmation (--confirm) is required before sending G-code to hardware")
        }
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.path
        guard resolved.hasPrefix("/dev/cu.") || resolved.hasPrefix("/dev/tty.") else {
            throw RenderError(description: "serial streaming only writes to /dev/cu.* or /dev/tty.* device nodes, refusing '\(path)'")
        }
        guard FileManager.default.fileExists(atPath: resolved) else {
            throw RenderError(description: "serial port '\(path)' not found")
        }
        let fd = Darwin.open(resolved, O_RDWR | O_NOCTTY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            throw RenderError(description: "cannot open serial port '\(resolved)': \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFCHR else {
            throw RenderError(description: "serial streaming refused '\(path)': not a character device")
        }
        let safeBaud = min(max(baud, 50), 4_000_000)
        var tty = termios()
        if tcgetattr(fd, &tty) == 0 {
            cfmakeraw(&tty)
            cfsetspeed(&tty, speed_t(safeBaud))
            tty.c_cflag |= tcflag_t(CLOCAL | CREAD)
            _ = tcsetattr(fd, TCSANOW, &tty)
        }
        // Opening a USB-serial port toggles DTR and resets Arduino/GRBL boards; wait for the
        // bootloader to finish and flush any startup noise before sending line 1.
        if resetDelay > 0 {
            let bootDeadline = Date().addingTimeInterval(resetDelay)
            while true {
                if Task.isCancelled {
                    throw RenderError(description: "serial G-code streaming cancelled before start")
                }
                let remaining = bootDeadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let sliceUs = useconds_t(min(remaining, 0.05) * 1_000_000.0)
                if sliceUs > 0 { Darwin.usleep(sliceUs) }
            }
            _ = Darwin.tcflush(fd, TCIFLUSH)
        }
        return try streamGCodeLines(gcode, overFD: fd, waitForOK: waitForOK, ackTimeout: ackTimeout)
    }

    /// Sends GRBL real-time feed-hold (`!`, 0x21) followed by soft-reset (Ctrl-X, 0x18) so the
    /// controller immediately halts queued moves before the port is closed.
    private nonisolated static func sendGRBLStop(overFD fd: Int32) {
        let stopBytes: [UInt8] = [0x21, 0x18]
        for byte in stopBytes {
            var b = byte
            var n = Darwin.write(fd, &b, 1)
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&pfd, 1, 50) > 0 {
                    n = Darwin.write(fd, &b, 1)
                }
            }
            _ = n
        }
    }

    /// Streams G-code line-by-line over an already-opened non-blocking file descriptor,
    /// optionally waiting for an `"ok"` response per line (GRBL/Marlin protocol).
    public nonisolated static func streamGCodeLines(
        _ gcode: String,
        overFD fd: Int32,
        waitForOK: Bool = true,
        ackTimeout: TimeInterval = 120.0
    ) throws -> Int {
        let lines = gcode
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let timeout = max(0.05, ackTimeout)
        var readBuffer = Data()
        var scratch = [UInt8](repeating: 0, count: 256)
        var sent = 0

        for (idx, line) in lines.enumerated() {
            if Task.isCancelled {
                sendGRBLStop(overFD: fd)
                throw RenderError(description: "serial G-code streaming cancelled after \(sent) lines")
            }
            let payload = Data((line + "\n").utf8)
            let writeDeadline = Date().addingTimeInterval(timeout)
            var written = 0
            while written < payload.count {
                if Task.isCancelled {
                    sendGRBLStop(overFD: fd)
                    throw RenderError(description: "serial G-code streaming cancelled after \(sent) lines")
                }
                let n: Int = payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(fd, base.advanced(by: written), payload.count - written)
                }
                if n > 0 {
                    written += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    let remaining = writeDeadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        throw RenderError(description: "timed out writing line \(idx + 1) to serial port")
                    }
                    let sliceMs = Int32(max(1.0, min(remaining * 1000.0, 100.0)))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let rc = Darwin.poll(&pfd, 1, sliceMs)
                    if rc == 0 {
                        continue
                    }
                    if rc < 0 {
                        if errno == EINTR { continue }
                        throw RenderError(description: "serial poll write failed on line \(idx + 1): \(String(cString: strerror(errno)))")
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        throw RenderError(description: "serial device disconnected while writing line \(idx + 1)")
                    }
                    continue
                }
                throw RenderError(description: "serial write failed on line \(idx + 1): \(String(cString: strerror(errno)))")
            }

            if waitForOK {
                let ackDeadline = Date().addingTimeInterval(timeout)
                var gotOK = false
                while !gotOK {
                    if Task.isCancelled {
                        sendGRBLStop(overFD: fd)
                        throw RenderError(description: "serial G-code streaming cancelled after \(sent) lines")
                    }
                    if let nl = readBuffer.firstIndex(of: 0x0A) {
                        let lineData = readBuffer.subdata(in: readBuffer.startIndex..<nl)
                        readBuffer.removeSubrange(readBuffer.startIndex...nl)
                        let reply = (String(data: lineData, encoding: .utf8) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                        if reply == "ok" || reply.hasPrefix("ok ") {
                            gotOK = true
                            break
                        }
                        if reply.hasPrefix("error") || reply.hasPrefix("alarm") {
                            throw RenderError(description: "serial device reported '\(reply)' on line \(idx + 1) ('\(line)')")
                        }
                        continue
                    }
                    let remaining = ackDeadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        throw RenderError(description: "timed out waiting for 'ok' from serial device on line \(idx + 1) ('\(line)')")
                    }
                    let sliceMs = Int32(max(1.0, min(remaining * 1000.0, 100.0)))
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let rc = Darwin.poll(&pfd, 1, sliceMs)
                    if rc == 0 {
                        continue
                    }
                    if rc < 0 {
                        if errno == EINTR { continue }
                        throw RenderError(description: "serial poll read failed on line \(idx + 1): \(String(cString: strerror(errno)))")
                    }
                    let n = Darwin.read(fd, &scratch, scratch.count)
                    if n > 0 {
                        readBuffer.append(contentsOf: scratch[0..<n])
                    } else if n == 0 {
                        throw RenderError(description: "serial device closed connection while waiting for 'ok' on line \(idx + 1)")
                    } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                        throw RenderError(description: "serial read failed on line \(idx + 1): \(String(cString: strerror(errno)))")
                    }
                }
            }
            sent += 1
        }
        return sent
    }
}
