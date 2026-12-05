import Foundation

/// Normalized 2D coordinate or displacement vector (`0...1` across a surface).
public struct Vec2D: Sendable, Equatable, Codable {
    public var x: Double
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = Vec2D(0, 0)
}

/// Standard multi-aspect composition targets for responsive surface output (`KRAMA_SPEC.md` Phase 6.6).
public enum AspectTarget: String, Sendable, CaseIterable, Codable {
    case native
    case r16x9
    case r16x10
    case r4x3
    case r9x16
    case r1x1
    case r21x9

    public var label: String {
        switch self {
        case .native: "Native"
        case .r16x9: "16:9"
        case .r16x10: "16:10"
        case .r4x3: "4:3"
        case .r9x16: "9:16"
        case .r1x1: "1:1"
        case .r21x9: "21:9"
        }
    }

    public var ratio: Double? {
        switch self {
        case .native: nil
        case .r16x9: 16.0 / 9.0
        case .r16x10: 16.0 / 10.0
        case .r4x3: 4.0 / 3.0
        case .r9x16: 9.0 / 16.0
        case .r1x1: 1.0
        case .r21x9: 21.0 / 9.0
        }
    }

    public static func from(label: String) -> AspectTarget? {
        let low = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allCases.first { $0.rawValue.lowercased() == low || $0.label.lowercased() == low }
    }

    /// Computes output pixel dimensions fitting the chosen aspect inside `(maxWidth, maxHeight)`.
    public func resolvedPixels(maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        let w = max(64, maxWidth)
        let h = max(64, maxHeight)
        guard let targetRatio = ratio else { return (w, h) }
        let currentRatio = Double(w) / Double(h)
        if currentRatio > targetRatio {
            let fittedW = max(64, Int((Double(h) * targetRatio).rounded()))
            return (fittedW, h)
        } else {
            let fittedH = max(64, Int((Double(w) / targetRatio).rounded()))
            return (w, fittedH)
        }
    }
}

/// Projector soft-edge blending ramp parameters (`0...0.5` feather widths and gamma curve).
public struct EdgeBlend: Sendable, Equatable, Codable {
    public var left: Double = 0
    public var right: Double = 0
    public var top: Double = 0
    public var bottom: Double = 0
    public var gamma: Double = 2.2

    public init(left: Double = 0, right: Double = 0, top: Double = 0, bottom: Double = 0, gamma: Double = 2.2) {
        self.left = min(max(left, 0), 0.5)
        self.right = min(max(right, 0), 0.5)
        self.top = min(max(top, 0), 0.5)
        self.bottom = min(max(bottom, 0), 0.5)
        self.gamma = min(max(gamma, 1.0), 3.5)
    }

    /// Computes smooth gamma-compensated attenuation (`0...1`) at normalized UV `(u, v)`.
    public func attenuation(u: Double, v: Double) -> Double {
        let invGamma = 1.0 / max(1.0, gamma)
        func ramp(_ dist: Double, _ width: Double) -> Double {
            guard width > 0.0005 else { return 1.0 }
            let t = min(max(dist / width, 0.0), 1.0)
            let smooth = t * t * (3.0 - 2.0 * t)
            return pow(smooth, invGamma)
        }
        return ramp(u, left) * ramp(1.0 - u, right) * ramp(v, top) * ramp(1.0 - v, bottom)
    }
}

/// Closed cubic Bezier mask polygon (`KRAMA_SPEC.md` Phase 6.6).
public struct BezierMask: Sendable, Equatable, Codable {
    public struct Vertex: Sendable, Equatable, Codable {
        public var anchor: Vec2D
        public var inHandle: Vec2D
        public var outHandle: Vec2D

        public init(anchor: Vec2D, inHandle: Vec2D, outHandle: Vec2D) {
            self.anchor = anchor
            self.inHandle = inHandle
            self.outHandle = outHandle
        }
    }

    public var enabled: Bool = false
    public var inverted: Bool = false
    public var feather: Double = 0.02
    public var vertices: [Vertex] = BezierMask.defaultLoop()

    public init(enabled: Bool = false, inverted: Bool = false, feather: Double = 0.02, vertices: [Vertex] = BezierMask.defaultLoop()) {
        self.enabled = enabled
        self.inverted = inverted
        self.feather = min(max(feather, 0), 0.25)
        self.vertices = vertices
    }

    /// Default 4-node smooth superellipse loop centered inside `[0.1, 0.9]^2`.
    public static func defaultLoop() -> [Vertex] {
        let k = 0.22
        return [
            Vertex(anchor: Vec2D(0.5, 0.10), inHandle: Vec2D(0.5 - k, 0.10), outHandle: Vec2D(0.5 + k, 0.10)),
            Vertex(anchor: Vec2D(0.90, 0.5), inHandle: Vec2D(0.90, 0.5 - k), outHandle: Vec2D(0.90, 0.5 + k)),
            Vertex(anchor: Vec2D(0.5, 0.90), inHandle: Vec2D(0.5 + k, 0.90), outHandle: Vec2D(0.5 - k, 0.90)),
            Vertex(anchor: Vec2D(0.10, 0.5), inHandle: Vec2D(0.10, 0.5 + k), outHandle: Vec2D(0.10, 0.5 - k)),
        ]
    }

    /// Subdivides all cubic Bezier segments into a closed polygon for GPU SDF evaluation & tests.
    public func sampledPolygon(segmentsPerEdge: Int = 12) -> [Vec2D] {
        guard vertices.count >= 3 else { return [] }
        let steps = max(2, segmentsPerEdge)
        var pts: [Vec2D] = []
        pts.reserveCapacity(vertices.count * steps)
        for i in vertices.indices {
            let a = vertices[i]
            let b = vertices[(i + 1) % vertices.count]
            for s in 0..<steps {
                let t = Double(s) / Double(steps)
                let mt = 1.0 - t
                let mt2 = mt * mt
                let t2 = t * t
                let w0 = mt2 * mt
                let w1 = 3.0 * mt2 * t
                let w2 = 3.0 * mt * t2
                let w3 = t2 * t
                let x = w0 * a.anchor.x + w1 * a.outHandle.x + w2 * b.inHandle.x + w3 * b.anchor.x
                let y = w0 * a.anchor.y + w1 * a.outHandle.y + w2 * b.inHandle.y + w3 * b.anchor.y
                pts.append(Vec2D(x, y))
            }
        }
        return pts
    }

    /// Evaluates mask coverage (`0...1`) at normalized coordinate `(x, y)` (CPU reference matching GPU shader).
    public func coverage(at p: Vec2D) -> Double {
        guard enabled else { return 1.0 }
        let poly = sampledPolygon(segmentsPerEdge: 12)
        guard poly.count >= 3 else { return 1.0 }

        var inside = false
        var minDistSq = Double.greatestFiniteMagnitude
        var j = poly.count - 1
        for i in poly.indices {
            let a = poly[i]
            let b = poly[j]
            if (a.y > p.y) != (b.y > p.y) {
                let xCross = (b.x - a.x) * (p.y - a.y) / ((b.y - a.y) == 0 ? 1e-9 : (b.y - a.y)) + a.x
                if p.x < xCross { inside.toggle() }
            }
            let abx = b.x - a.x
            let aby = b.y - a.y
            let lenSq = abx * abx + aby * aby
            let t = lenSq > 1e-9 ? min(max(((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq, 0), 1) : 0
            let dx = p.x - (a.x + t * abx)
            let dy = p.y - (a.y + t * aby)
            minDistSq = min(minDistSq, dx * dx + dy * dy)
            j = i
        }
        let dist = sqrt(minDistSq)
        let signed = inside ? dist : -dist
        let halfFeather = max(0.001, feather * 0.5)
        let raw = min(max((signed + halfFeather) / (2.0 * halfFeather), 0), 1)
        let smooth = raw * raw * (3.0 - 2.0 * raw)
        return inverted ? (1.0 - smooth) : smooth
    }
}

/// One mappable output slice supporting perspective quad warp, subdivision mesh warp,
/// source crop rect, slice group assignment, and optional dedicated live input port.
public struct WarpSlice: Sendable, Equatable, Codable, Identifiable {
    public var id: Int
    public var name: String
    /// 0-based slice group (`0...3`, displayed as Group 1..4).
    public var groupIndex: Int
    public var enabled: Bool
    public var opacity: Double

    /// Source sub-rectangle (`0...1`) sampled from the slice's live input texture.
    public var srcX: Double
    public var srcY: Double
    public var srcW: Double
    public var srcH: Double

    /// Perspective Quad Warp output corners (`0...1`).
    public var tl: Vec2D
    public var tr: Vec2D
    public var br: Vec2D
    public var bl: Vec2D

    /// Mesh Warp grid dimensions (`2...6`) and additive normalized vertex displacements (`cols * rows`).
    public var meshCols: Int
    public var meshRows: Int
    public var meshOffsets: [Vec2D]

    public init(id: Int = 1, groupIndex: Int = 0) {
        self.id = id
        self.name = "Slice \(id)"
        self.groupIndex = min(max(groupIndex, 0), 3)
        self.enabled = true
        self.opacity = 1.0
        self.srcX = 0
        self.srcY = 0
        self.srcW = 1
        self.srcH = 1
        self.tl = Vec2D(0, 0)
        self.tr = Vec2D(1, 0)
        self.br = Vec2D(1, 1)
        self.bl = Vec2D(0, 1)
        self.meshCols = 3
        self.meshRows = 3
        self.meshOffsets = Array(repeating: .zero, count: 9)
    }

    public mutating func resizeMesh(cols: Int, rows: Int) {
        let nextC = min(max(cols, 2), 6)
        let nextR = min(max(rows, 2), 6)
        guard nextC != meshCols || nextR != meshRows || meshOffsets.count != nextC * nextR else { return }
        var next = Array(repeating: Vec2D.zero, count: nextC * nextR)
        for r in 0..<nextR {
            for c in 0..<nextC {
                let u = Double(c) / Double(max(1, nextC - 1))
                let v = Double(r) / Double(max(1, nextR - 1))
                next[r * nextC + c] = sampleMeshOffset(u: u, v: v)
            }
        }
        meshCols = nextC
        meshRows = nextR
        meshOffsets = next
    }

    public mutating func setMeshOffset(col: Int, row: Int, dx: Double, dy: Double) {
        guard col >= 0, col < meshCols, row >= 0, row < meshRows else { return }
        ensureMeshStorage()
        meshOffsets[row * meshCols + col] = Vec2D(min(max(dx, -0.5), 0.5), min(max(dy, -0.5), 0.5))
    }

    public func meshOffset(col: Int, row: Int) -> Vec2D {
        guard col >= 0, col < meshCols, row >= 0, row < meshRows,
              row * meshCols + col < meshOffsets.count else { return .zero }
        return meshOffsets[row * meshCols + col]
    }

    private mutating func ensureMeshStorage() {
        let target = meshCols * meshRows
        if meshOffsets.count != target {
            meshOffsets = Array(repeating: .zero, count: target)
        }
    }

    /// Evaluates smooth bilinear interpolation of mesh vertex offsets at `(u, v)` in `0...1`.
    public func sampleMeshOffset(u: Double, v: Double) -> Vec2D {
        guard meshCols >= 2, meshRows >= 2, meshOffsets.count == meshCols * meshRows else { return .zero }
        let fx = min(max(u, 0), 1) * Double(meshCols - 1)
        let fy = min(max(v, 0), 1) * Double(meshRows - 1)
        let c0 = min(meshCols - 2, Int(floor(fx)))
        let r0 = min(meshRows - 2, Int(floor(fy)))
        let tx = fx - Double(c0)
        let ty = fy - Double(r0)

        let p00 = meshOffsets[r0 * meshCols + c0]
        let p10 = meshOffsets[r0 * meshCols + c0 + 1]
        let p01 = meshOffsets[(r0 + 1) * meshCols + c0]
        let p11 = meshOffsets[(r0 + 1) * meshCols + c0 + 1]

        let dx = (1 - ty) * ((1 - tx) * p00.x + tx * p10.x) + ty * ((1 - tx) * p01.x + tx * p11.x)
        let dy = (1 - ty) * ((1 - tx) * p00.y + tx * p10.y) + ty * ((1 - tx) * p01.y + tx * p11.y)
        return Vec2D(dx, dy)
    }

    /// Solves a 3×3 planar projective homography mapping unit square `(0,0),(1,0),(1,1),(0,1)`
    /// onto `(tl, tr, br, bl)` so subdivided quads remain perspective-correct.
    public func homographyColumns() -> (c0: (Double, Double, Double), c1: (Double, Double, Double), c2: (Double, Double, Double)) {
        let x0 = tl.x, y0 = tl.y
        let x1 = tr.x, y1 = tr.y
        let x2 = br.x, y2 = br.y
        let x3 = bl.x, y3 = bl.y

        let dx1 = x1 - x2
        let dx2 = x3 - x2
        let sx = x0 - x1 + x2 - x3
        let dy1 = y1 - y2
        let dy2 = y3 - y2
        let sy = y0 - y1 + y2 - y3

        let det = dx1 * dy2 - dx2 * dy1
        let g: Double
        let h: Double
        if abs(det) > 1e-9 {
            g = (sx * dy2 - dx2 * sy) / det
            h = (dx1 * sy - sx * dy1) / det
        } else {
            g = 0
            h = 0
        }

        let a = x1 - x0 + g * x1
        let b = x3 - x0 + h * x3
        let c = x0
        let d = y1 - y0 + g * y1
        let e = y3 - y0 + h * y3
        let f = y0

        return ((a, d, g), (b, e, h), (c, f, 1.0))
    }

    /// Evaluates mapped surface coordinate `(x, y)` for normalized input `(u, v)` using
    /// projective quad homography plus additive mesh warp displacement.
    public func evaluatePoint(u: Double, v: Double) -> Vec2D {
        let (c0, c1, c2) = homographyColumns()
        let w = c0.2 * u + c1.2 * v + c2.2
        let invW = abs(w) > 1e-6 ? (1.0 / w) : 1.0
        let qx = (c0.0 * u + c1.0 * v + c2.0) * invW
        let qy = (c0.1 * u + c1.1 * v + c2.1) * invW
        let offset = sampleMeshOffset(u: u, v: v)
        return Vec2D(qx + offset.x, qy + offset.y)
    }
}

/// Triggerable mapping snapshot storing slice warps, groups, aspect, blend, and Bezier mask.
public struct MappingPreset: Sendable, Equatable, Codable, Identifiable {
    public var id: String { name }
    public var name: String
    public var aspectTarget: AspectTarget
    public var edgeBlend: EdgeBlend
    public var mask: BezierMask
    public var slices: [WarpSlice]
    public var groupOpacities: [Double]

    public init(
        name: String,
        aspectTarget: AspectTarget,
        edgeBlend: EdgeBlend,
        mask: BezierMask,
        slices: [WarpSlice],
        groupOpacities: [Double]
    ) {
        self.name = name
        self.aspectTarget = aspectTarget
        self.edgeBlend = edgeBlend
        self.mask = mask
        self.slices = slices
        self.groupOpacities = groupOpacities
    }
}

/// Complete SurfaceNode mapping state: slices, group faders, quad/mesh warps, Bezier mask,
/// soft-edge blending, multi-aspect target, and triggerable mapping presets (`KRAMA_SPEC.md` Phase 6.6).
public struct SurfaceMappingState: Sendable, Equatable, Codable {
    public static let maxSlices = 8
    public static let maxGroups = 4

    public var aspectTarget: AspectTarget = .native
    public var slices: [WarpSlice] = [WarpSlice(id: 1, groupIndex: 0)]
    public var activeSliceIndex: Int = 0
    public var groupOpacities: [Double] = [1, 1, 1, 1]
    public var edgeBlend = EdgeBlend()
    public var mask = BezierMask()
    public var showCalibrationGrid = false
    public var presets: [MappingPreset] = []
    public var activePresetName: String? = nil

    public init() {}

    public var activeSlice: WarpSlice {
        get {
            let idx = min(max(0, activeSliceIndex), slices.count - 1)
            return slices[idx]
        }
        set {
            let idx = min(max(0, activeSliceIndex), slices.count - 1)
            slices[idx] = newValue
        }
    }

    public mutating func setSliceCount(_ count: Int) {
        let clamped = min(max(count, 1), Self.maxSlices)
        if clamped > slices.count {
            for idx in (slices.count + 1)...clamped {
                var slice = WarpSlice(id: idx, groupIndex: (idx - 1) % Self.maxGroups)
                // Stagger new slices slightly in a tidy horizontal grid when first added.
                let col = Double((idx - 1) % 2)
                let row = Double(((idx - 1) / 2) % 2)
                let w = 0.46, h = 0.46
                let x0 = 0.03 + col * 0.48
                let y0 = 0.03 + row * 0.48
                slice.tl = Vec2D(x0, y0)
                slice.tr = Vec2D(x0 + w, y0)
                slice.br = Vec2D(x0 + w, y0 + h)
                slice.bl = Vec2D(x0, y0 + h)
                slices.append(slice)
            }
        } else if clamped < slices.count {
            slices.removeLast(slices.count - clamped)
            activeSliceIndex = min(activeSliceIndex, max(0, slices.count - 1))
        }
    }

    /// Effective opacity multiplying slice enable state, slice fader, and its slice group fader.
    public func effectiveOpacity(for slice: WarpSlice) -> Double {
        guard slice.enabled else { return 0 }
        let g = (0..<groupOpacities.count).contains(slice.groupIndex) ? groupOpacities[slice.groupIndex] : 1.0
        return min(max(slice.opacity * g, 0), 1)
    }

    public mutating func savePreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = MappingPreset(
            name: trimmed,
            aspectTarget: aspectTarget,
            edgeBlend: edgeBlend,
            mask: mask,
            slices: slices,
            groupOpacities: groupOpacities
        )
        if let idx = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            presets[idx] = preset
        } else {
            presets.append(preset)
        }
        activePresetName = trimmed
    }

    @discardableResult
    public mutating func triggerPreset(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preset = presets.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return false
        }
        aspectTarget = preset.aspectTarget
        edgeBlend = preset.edgeBlend
        mask = preset.mask
        slices = preset.slices.isEmpty ? [WarpSlice(id: 1, groupIndex: 0)] : preset.slices
        groupOpacities = preset.groupOpacities.count == Self.maxGroups ? preset.groupOpacities : [1, 1, 1, 1]
        activeSliceIndex = min(activeSliceIndex, max(0, slices.count - 1))
        activePresetName = preset.name
        return true
    }

    @discardableResult
    public mutating func deletePreset(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = presets.count
        presets.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if activePresetName?.caseInsensitiveCompare(trimmed) == .orderedSame {
            activePresetName = nil
        }
        return presets.count < before
    }
}
