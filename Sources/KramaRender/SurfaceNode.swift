import Foundation
import KramaCore
import Metal

/// GPU projection-mapping surface node supporting perspective quad warp, subdivided mesh warp,
/// closed Bezier masks, projector soft-edge blending, slice groups with group faders, live
/// per-slice inputs, triggerable presets, and responsive multi-aspect composition targets
/// (`KRAMA_SPEC.md` Phase 6.6).
@MainActor
public final class SurfaceNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public enum DragHandle: Equatable, Sendable {
        case corner(sliceIndex: Int, cornerIndex: Int)  // 0=tl, 1=tr, 2=br, 3=bl
        case meshPoint(sliceIndex: Int, col: Int, row: Int)
        case maskVertex(index: Int)
    }

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    public var state = SurfaceMappingState() {
        didSet {
            dirty = true
            updateStatusBadge()
        }
    }
    public var meshSubdivisions: Int = 16 {
        didSet {
            let clamped = min(max(meshSubdivisions, 4), 32)
            if meshSubdivisions != clamped { meshSubdivisions = clamped }
            dirty = true
        }
    }
    public var snapHandles: Bool = false

    private let context: RenderContext
    private let slicePipeline: MTLRenderPipelineState
    private let fallbackPipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState
    private var inputs: [String: MTLTexture] = [:]
    private var baseSize = (width: 1280, height: 720)
    private var targetTexture: MTLTexture?
    private var dirty = true

    private struct VertexIn {
        var pos: SIMD2<Float>
        var texUV: SIMD2<Float>
        var localUV: SIMD2<Float>
    }

    private struct LineVertexIn {
        var pos: SIMD2<Float>
        var color: SIMD4<Float>
    }

    private struct SliceUniforms {
        var opacity: Float
        var blendLeft: Float
        var blendRight: Float
        var blendTop: Float
        var blendBottom: Float
        var blendGamma: Float
        var maskEnabled: Int32
        var maskInverted: Int32
        var maskFeather: Float
        var polyCount: Int32
        var pad0: Float = 0
        var pad1: Float = 0
        // Up to 64 sampled Bezier mask polygon points stored in packed float4 pairs `(x0, y0, x1, y1)`.
        var polyPairs: (
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
        ) = (
            .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero,
            .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero,
            .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero,
            .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero
        )
    }

    public init(id: NodeID, context: RenderContext, aspect: AspectTarget = .native, width: Int = 1280, height: Int = 720) throws {
        self.id = id
        self.context = context
        self.baseSize = (max(64, width), max(64, height))
        self.state.aspectTarget = aspect

        let lib = try context.device.makeLibrary(source: Self.metalSource, options: nil)
        slicePipeline = try Self.makePipeline(device: context.device, lib: lib, vertex: "surfaceSliceVS", fragment: "surfaceSliceFS", blend: true)
        fallbackPipeline = try Self.makePipeline(device: context.device, lib: lib, vertex: "surfaceSliceVS", fragment: "surfaceGridFillFS", blend: true)
        linePipeline = try Self.makePipeline(device: context.device, lib: lib, vertex: "surfaceLineVS", fragment: "surfaceLineFS", blend: true)
        updateStatusBadge()
    }

    private static func makePipeline(
        device: MTLDevice,
        lib: MTLLibrary,
        vertex: String,
        fragment: String,
        blend: Bool
    ) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: vertex)
        d.fragmentFunction = lib.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        if blend {
            d.colorAttachments[0].isBlendingEnabled = true
            d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            d.colorAttachments[0].sourceAlphaBlendFactor = .one
            d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        return try device.makeRenderPipelineState(descriptor: d)
    }

    public func setPixelSize(width: Int, height: Int) {
        let next = (max(64, width), max(64, height))
        guard next != baseSize else { return }
        baseSize = next
        dirty = true
    }

    public var needsRender: Bool { dirty }

    public var expectedInputPorts: [KramaCore.Port] {
        [KramaCore.Port("in", .texture)] + (1...state.slices.count).map { KramaCore.Port("slice\($0)", .texture) }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures
        dirty = true
    }

    private func updateStatusBadge() {
        var parts: [String] = []
        if state.aspectTarget != .native { parts.append(state.aspectTarget.label) }
        if state.slices.count > 1 { parts.append("\(state.slices.count) slices") }
        if let p = state.activePresetName { parts.append("Preset: \(p)") }
        if state.showCalibrationGrid { parts.append("GRID") }
        statusBadge = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Descriptors (`ParamSpec`)

    public var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            ParamSpec("slices", .number(1...Double(SurfaceMappingState.maxSlices)), "number of output slices on this surface", group: "Surface", step: 1),
            ParamSpec("active_slice", .number(1...Double(max(1, state.slices.count))), "slice currently edited by Quad & Mesh Warp controls", group: "Surface", step: 1),
            ParamSpec("aspect", .choice(AspectTarget.allCases.map(\.label)), "responsive target composition aspect ratio", group: "Surface"),
            ParamSpec("calibration", .bool, "show alignment grid, corner handles, and Bezier mask overlay", group: "Surface"),
        ]
        if !state.presets.isEmpty {
            specs.append(ParamSpec("preset", .choice(state.presets.map(\.name)), "trigger a saved mapping preset", group: "Surface"))
        }

        specs += [
            ParamSpec("slice_enabled", .bool, "enable/disable the active slice", group: "Slice"),
            ParamSpec("slice_group", .number(1...Double(SurfaceMappingState.maxGroups)), "assign active slice to group 1..4", group: "Slice", step: 1),
            ParamSpec("slice_opacity", .number(0...1), "active slice opacity", group: "Slice"),
            ParamSpec("slice_src_x", .number(0...0.95), "source texture crop left", group: "Slice"),
            ParamSpec("slice_src_y", .number(0...0.95), "source texture crop top", group: "Slice"),
            ParamSpec("slice_src_w", .number(0.05...1), "source texture crop width", group: "Slice"),
            ParamSpec("slice_src_h", .number(0.05...1), "source texture crop height", group: "Slice"),

            ParamSpec("tl_x", .number(-0.25...1.25), "top-left corner X", group: "Quad Warp"),
            ParamSpec("tl_y", .number(-0.25...1.25), "top-left corner Y", group: "Quad Warp"),
            ParamSpec("tr_x", .number(-0.25...1.25), "top-right corner X", group: "Quad Warp"),
            ParamSpec("tr_y", .number(-0.25...1.25), "top-right corner Y", group: "Quad Warp"),
            ParamSpec("br_x", .number(-0.25...1.25), "bottom-right corner X", group: "Quad Warp"),
            ParamSpec("br_y", .number(-0.25...1.25), "bottom-right corner Y", group: "Quad Warp"),
            ParamSpec("bl_x", .number(-0.25...1.25), "bottom-left corner X", group: "Quad Warp"),
            ParamSpec("bl_y", .number(-0.25...1.25), "bottom-left corner Y", group: "Quad Warp"),

            ParamSpec("mesh_cols", .number(2...6), "horizontal mesh warp grid columns", group: "Mesh Warp", step: 1),
            ParamSpec("mesh_rows", .number(2...6), "vertical mesh warp grid rows", group: "Mesh Warp", step: 1),
            ParamSpec("mesh_center_dx", .number(-0.5...0.5), "center control handle horizontal bow", group: "Mesh Warp"),
            ParamSpec("mesh_center_dy", .number(-0.5...0.5), "center control handle vertical bow", group: "Mesh Warp"),

            ParamSpec("group1_opacity", .number(0...1), "master fader for Slice Group 1", group: "Slice Groups"),
            ParamSpec("group2_opacity", .number(0...1), "master fader for Slice Group 2", group: "Slice Groups"),
            ParamSpec("group3_opacity", .number(0...1), "master fader for Slice Group 3", group: "Slice Groups"),
            ParamSpec("group4_opacity", .number(0...1), "master fader for Slice Group 4", group: "Slice Groups"),

            ParamSpec("blend_left", .number(0...0.5), "projector soft-edge left feather", group: "Edge Blend"),
            ParamSpec("blend_right", .number(0...0.5), "projector soft-edge right feather", group: "Edge Blend"),
            ParamSpec("blend_top", .number(0...0.5), "projector soft-edge top feather", group: "Edge Blend"),
            ParamSpec("blend_bottom", .number(0...0.5), "projector soft-edge bottom feather", group: "Edge Blend"),
            ParamSpec("blend_gamma", .number(1.0...3.5), "soft-edge blend gamma curve", group: "Edge Blend"),

            ParamSpec("mask_enabled", .bool, "apply closed Bezier mask", group: "Bezier Mask"),
            ParamSpec("mask_inverted", .bool, "cut hole instead of keeping inside", group: "Bezier Mask"),
            ParamSpec("mask_feather", .number(0...0.25), "Bezier mask edge softness", group: "Bezier Mask"),
        ]
        return specs
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("slices", .float(let v)):
            state.setSliceCount(Int(clampingRounded: v, to: 1...32))
        case ("active_slice", .float(let v)):
            state.activeSliceIndex = Int(clampingRounded: v, to: 1...max(1, state.slices.count)) - 1
        case ("aspect", .string(let s)):
            if let a = AspectTarget.from(label: s) { state.aspectTarget = a }
        case ("calibration", .bool(let on)):
            state.showCalibrationGrid = on
        case ("preset", .string(let name)):
            _ = state.triggerPreset(named: name)

        case ("slice_enabled", .bool(let on)):
            state.activeSlice.enabled = on
        case ("slice_group", .float(let v)):
            state.activeSlice.groupIndex = min(max(0, Int(v.rounded()) - 1), SurfaceMappingState.maxGroups - 1)
        case ("slice_opacity", .float(let v)):
            state.activeSlice.opacity = min(max(v, 0), 1)
        case ("slice_src_x", .float(let v)):
            state.activeSlice.srcX = min(max(v, 0), 0.95)
        case ("slice_src_y", .float(let v)):
            state.activeSlice.srcY = min(max(v, 0), 0.95)
        case ("slice_src_w", .float(let v)):
            state.activeSlice.srcW = min(max(v, 0.05), 1)
        case ("slice_src_h", .float(let v)):
            state.activeSlice.srcH = min(max(v, 0.05), 1)

        case ("tl_x", .float(let v)): state.activeSlice.tl.x = min(max(v, -0.25), 1.25)
        case ("tl_y", .float(let v)): state.activeSlice.tl.y = min(max(v, -0.25), 1.25)
        case ("tr_x", .float(let v)): state.activeSlice.tr.x = min(max(v, -0.25), 1.25)
        case ("tr_y", .float(let v)): state.activeSlice.tr.y = min(max(v, -0.25), 1.25)
        case ("br_x", .float(let v)): state.activeSlice.br.x = min(max(v, -0.25), 1.25)
        case ("br_y", .float(let v)): state.activeSlice.br.y = min(max(v, -0.25), 1.25)
        case ("bl_x", .float(let v)): state.activeSlice.bl.x = min(max(v, -0.25), 1.25)
        case ("bl_y", .float(let v)): state.activeSlice.bl.y = min(max(v, -0.25), 1.25)

        case ("mesh_cols", .float(let v)):
            var s = state.activeSlice
            s.resizeMesh(cols: Int(v.rounded()), rows: s.meshRows)
            state.activeSlice = s
        case ("mesh_rows", .float(let v)):
            var s = state.activeSlice
            s.resizeMesh(cols: s.meshCols, rows: Int(v.rounded()))
            state.activeSlice = s
        case ("mesh_center_dx", .float(let v)):
            var s = state.activeSlice
            let c = s.meshCols / 2
            let r = s.meshRows / 2
            let old = s.meshOffset(col: c, row: r)
            s.setMeshOffset(col: c, row: r, dx: v, dy: old.y)
            state.activeSlice = s
        case ("mesh_center_dy", .float(let v)):
            var s = state.activeSlice
            let c = s.meshCols / 2
            let r = s.meshRows / 2
            let old = s.meshOffset(col: c, row: r)
            s.setMeshOffset(col: c, row: r, dx: old.x, dy: v)
            state.activeSlice = s

        case ("group1_opacity", .float(let v)): state.groupOpacities[0] = min(max(v, 0), 1)
        case ("group2_opacity", .float(let v)): state.groupOpacities[1] = min(max(v, 0), 1)
        case ("group3_opacity", .float(let v)): state.groupOpacities[2] = min(max(v, 0), 1)
        case ("group4_opacity", .float(let v)): state.groupOpacities[3] = min(max(v, 0), 1)

        case ("blend_left", .float(let v)): state.edgeBlend.left = min(max(v, 0), 0.5)
        case ("blend_right", .float(let v)): state.edgeBlend.right = min(max(v, 0), 0.5)
        case ("blend_top", .float(let v)): state.edgeBlend.top = min(max(v, 0), 0.5)
        case ("blend_bottom", .float(let v)): state.edgeBlend.bottom = min(max(v, 0), 0.5)
        case ("blend_gamma", .float(let v)): state.edgeBlend.gamma = min(max(v, 1.0), 3.5)

        case ("mask_enabled", .bool(let on)): state.mask.enabled = on
        case ("mask_inverted", .bool(let on)): state.mask.inverted = on
        case ("mask_feather", .float(let v)): state.mask.feather = min(max(v, 0), 0.25)

        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        let s = state.activeSlice
        switch name {
        case "slices": return .float(Double(state.slices.count))
        case "active_slice": return .float(Double(state.activeSliceIndex + 1))
        case "aspect": return .string(state.aspectTarget.label)
        case "calibration": return .bool(state.showCalibrationGrid)
        case "preset": return state.activePresetName.map { .string($0) } ?? state.presets.first.map { .string($0.name) }

        case "slice_enabled": return .bool(s.enabled)
        case "slice_group": return .float(Double(s.groupIndex + 1))
        case "slice_opacity": return .float(s.opacity)
        case "slice_src_x": return .float(s.srcX)
        case "slice_src_y": return .float(s.srcY)
        case "slice_src_w": return .float(s.srcW)
        case "slice_src_h": return .float(s.srcH)

        case "tl_x": return .float(s.tl.x)
        case "tl_y": return .float(s.tl.y)
        case "tr_x": return .float(s.tr.x)
        case "tr_y": return .float(s.tr.y)
        case "br_x": return .float(s.br.x)
        case "br_y": return .float(s.br.y)
        case "bl_x": return .float(s.bl.x)
        case "bl_y": return .float(s.bl.y)

        case "mesh_cols": return .float(Double(s.meshCols))
        case "mesh_rows": return .float(Double(s.meshRows))
        case "mesh_center_dx": return .float(s.meshOffset(col: s.meshCols / 2, row: s.meshRows / 2).x)
        case "mesh_center_dy": return .float(s.meshOffset(col: s.meshCols / 2, row: s.meshRows / 2).y)

        case "group1_opacity": return .float(state.groupOpacities[0])
        case "group2_opacity": return .float(state.groupOpacities[1])
        case "group3_opacity": return .float(state.groupOpacities[2])
        case "group4_opacity": return .float(state.groupOpacities[3])

        case "blend_left": return .float(state.edgeBlend.left)
        case "blend_right": return .float(state.edgeBlend.right)
        case "blend_top": return .float(state.edgeBlend.top)
        case "blend_bottom": return .float(state.edgeBlend.bottom)
        case "blend_gamma": return .float(state.edgeBlend.gamma)

        case "mask_enabled": return .bool(state.mask.enabled)
        case "mask_inverted": return .bool(state.mask.inverted)
        case "mask_feather": return .float(state.mask.feather)
        default: return nil
        }
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        switch name {
        case "slices", "active_slice", "slice_group", "slice_opacity", "slice_src_w", "slice_src_h",
             "tr_x", "br_x", "br_y", "bl_y",
             "group1_opacity", "group2_opacity", "group3_opacity", "group4_opacity":
            .float(1.0)
        case "aspect":
            .string(AspectTarget.native.label)
        case "calibration", "mask_enabled", "mask_inverted":
            .bool(false)
        case "slice_enabled":
            .bool(true)
        case "mesh_cols", "mesh_rows":
            .float(3)
        case "blend_gamma":
            .float(2.2)
        case "mask_feather":
            .float(0.02)
        case "slice_src_x", "slice_src_y", "tl_x", "tl_y", "tr_y", "bl_x",
             "mesh_center_dx", "mesh_center_dy", "blend_left", "blend_right", "blend_top", "blend_bottom":
            .float(0.0)
        default:
            nil
        }
    }

    // MARK: - On-Canvas Interactive Warp Handle Hit-Testing

    /// Hit-tests interactive corner, mesh, or Bezier mask handles in normalized `0...1` coordinates.
    public func hitHandle(at p: Vec2D, threshold: Double = 0.045) -> DragHandle? {
        guard state.showCalibrationGrid || state.mask.enabled else { return nil }
        let threshSq = threshold * threshold
        let sIdx = min(max(0, state.activeSliceIndex), state.slices.count - 1)
        let s = state.slices[sIdx]

        // 1. Quad corners of the active slice take priority.
        let corners = [s.tl, s.tr, s.br, s.bl]
        for (ci, c) in corners.enumerated() {
            let dx = p.x - c.x, dy = p.y - c.y
            if dx * dx + dy * dy <= threshSq {
                return .corner(sliceIndex: sIdx, cornerIndex: ci)
            }
        }

        // 2. Interior mesh handles when calibration grid is visible.
        if state.showCalibrationGrid {
            for r in 0..<s.meshRows {
                for c in 0..<s.meshCols {
                    let isOuterCorner = (c == 0 || c == s.meshCols - 1) && (r == 0 || r == s.meshRows - 1)
                    if isOuterCorner { continue }
                    let u = Double(c) / Double(max(1, s.meshCols - 1))
                    let v = Double(r) / Double(max(1, s.meshRows - 1))
                    let pt = s.evaluatePoint(u: u, v: v)
                    let dx = p.x - pt.x, dy = p.y - pt.y
                    if dx * dx + dy * dy <= threshSq {
                        return .meshPoint(sliceIndex: sIdx, col: c, row: r)
                    }
                }
            }
        }

        // 3. Bezier mask anchor vertices.
        if state.mask.enabled {
            for (mi, v) in state.mask.vertices.enumerated() {
                let dx = p.x - v.anchor.x, dy = p.y - v.anchor.y
                if dx * dx + dy * dy <= threshSq {
                    return .maskVertex(index: mi)
                }
            }
        }
        return nil
    }

    /// Moves a corner, mesh control point, or Bezier mask vertex in normalized `0...1` space.
    public func dragHandle(_ handle: DragHandle, to p: Vec2D, snap: Bool = false) {
        let shouldSnap = snapHandles || snap
        let point = shouldSnap ? Vec2D((p.x * 20).rounded() / 20, (p.y * 20).rounded() / 20) : p
        switch handle {
        case .corner(let si, let ci):
            guard state.slices.indices.contains(si) else { return }
            let clamped = Vec2D(min(max(point.x, -0.25), 1.25), min(max(point.y, -0.25), 1.25))
            switch ci {
            case 0: state.slices[si].tl = clamped
            case 1: state.slices[si].tr = clamped
            case 2: state.slices[si].br = clamped
            case 3: state.slices[si].bl = clamped
            default: break
            }
        case .meshPoint(let si, let col, let row):
            guard state.slices.indices.contains(si) else { return }
            var s = state.slices[si]
            let u = Double(col) / Double(max(1, s.meshCols - 1))
            let v = Double(row) / Double(max(1, s.meshRows - 1))
            // Compute base quad point without mesh displacement so drag delta is exact.
            let (c0, c1, c2) = s.homographyColumns()
            let w = c0.2 * u + c1.2 * v + c2.2
            let invW = abs(w) > 1e-6 ? (1.0 / w) : 1.0
            let bx = (c0.0 * u + c1.0 * v + c2.0) * invW
            let by = (c0.1 * u + c1.1 * v + c2.1) * invW
            s.setMeshOffset(col: col, row: row, dx: point.x - bx, dy: point.y - by)
            state.slices[si] = s
        case .maskVertex(let index):
            guard state.mask.vertices.indices.contains(index) else { return }
            let old = state.mask.vertices[index].anchor
            let dx = min(max(point.x, 0), 1) - old.x
            let dy = min(max(point.y, 0), 1) - old.y
            state.mask.vertices[index].anchor = Vec2D(old.x + dx, old.y + dy)
            state.mask.vertices[index].inHandle.x += dx
            state.mask.vertices[index].inHandle.y += dy
            state.mask.vertices[index].outHandle.x += dx
            state.mask.vertices[index].outHandle.y += dy
        }
        dirty = true
    }

    // MARK: - Metal Rendering

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let resolved = state.aspectTarget.resolvedPixels(maxWidth: baseSize.width, maxHeight: baseSize.height)
        if targetTexture == nil || targetTexture?.width != resolved.width || targetTexture?.height != resolved.height {
            targetTexture = try? context.makeTarget(width: resolved.width, height: resolved.height)
        }
        guard let target = targetTexture else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let poly = state.mask.enabled ? state.mask.sampledPolygon(segmentsPerEdge: 12) : []
        var baseUniforms = makeUniforms(opacity: 1.0, poly: poly)

        let subdivisions = meshSubdivisions
        for slice in state.slices {
            let effOpacity = Float(state.effectiveOpacity(for: slice))
            guard effOpacity > 0.001 else { continue }
            let tex = inputs["slice\(slice.id)"] ?? inputs["in"]
            let vertices = buildSubdividedMesh(slice: slice, subdivisions: subdivisions)
            guard !vertices.isEmpty,
                  let vertexBuffer = context.device.makeBuffer(
                      bytes: vertices,
                      length: vertices.count * MemoryLayout<VertexIn>.stride,
                      options: .storageModeShared
                  )
            else { continue }

            baseUniforms.opacity = effOpacity
            if let tex {
                enc.setRenderPipelineState(slicePipeline)
                enc.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
                enc.setFragmentBytes(&baseUniforms, length: MemoryLayout<SliceUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            } else {
                enc.setRenderPipelineState(fallbackPipeline)
                enc.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
                enc.setFragmentBytes(&baseUniforms, length: MemoryLayout<SliceUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            }
        }

        if state.showCalibrationGrid {
            let lineVerts = buildCalibrationOverlay(poly: poly)
            if !lineVerts.isEmpty,
               let lineBuffer = context.device.makeBuffer(
                   bytes: lineVerts,
                   length: lineVerts.count * MemoryLayout<LineVertexIn>.stride,
                   options: .storageModeShared
               )
            {
                enc.setRenderPipelineState(linePipeline)
                enc.setVertexBuffer(lineBuffer, offset: 0, index: 0)
                enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lineVerts.count)
            }
        }

        enc.endEncoding()
        outputTexture = target
    }

    private func buildSubdividedMesh(slice: WarpSlice, subdivisions n: Int) -> [VertexIn] {
        var grid: [[VertexIn]] = []
        grid.reserveCapacity(n + 1)
        for r in 0...n {
            let v = Double(r) / Double(n)
            var row: [VertexIn] = []
            row.reserveCapacity(n + 1)
            for c in 0...n {
                let u = Double(c) / Double(n)
                let pt = slice.evaluatePoint(u: u, v: v)
                let tu = Float(slice.srcX + u * slice.srcW)
                let tv = Float(slice.srcY + v * slice.srcH)
                row.append(VertexIn(
                    pos: SIMD2(Float(pt.x), Float(pt.y)),
                    texUV: SIMD2(tu, tv),
                    localUV: SIMD2(Float(u), Float(v))
                ))
            }
            grid.append(row)
        }

        var tris: [VertexIn] = []
        tris.reserveCapacity(n * n * 6)
        for r in 0..<n {
            for c in 0..<n {
                let a = grid[r][c]
                let b = grid[r][c + 1]
                let d = grid[r + 1][c]
                let e = grid[r + 1][c + 1]
                tris.append(contentsOf: [a, b, d, b, e, d])
            }
        }
        return tris
    }

    private func buildCalibrationOverlay(poly: [Vec2D]) -> [LineVertexIn] {
        var verts: [LineVertexIn] = []
        let quadColor = SIMD4<Float>(0.25, 0.85, 1.0, 0.95)
        let activeColor = SIMD4<Float>(1.0, 0.72, 0.18, 0.95)
        let maskColor = SIMD4<Float>(1.0, 0.36, 0.62, 0.95)

        for (idx, slice) in state.slices.enumerated() {
            let color = (idx == state.activeSliceIndex) ? activeColor : quadColor
            let cols = max(2, slice.meshCols)
            let rows = max(2, slice.meshRows)
            for r in 0..<rows {
                let v = Double(r) / Double(rows - 1)
                for c in 0..<(cols - 1) {
                    let u0 = Double(c) / Double(cols - 1)
                    let u1 = Double(c + 1) / Double(cols - 1)
                    let p0 = slice.evaluatePoint(u: u0, v: v)
                    let p1 = slice.evaluatePoint(u: u1, v: v)
                    verts.append(LineVertexIn(pos: SIMD2(Float(p0.x), Float(p0.y)), color: color))
                    verts.append(LineVertexIn(pos: SIMD2(Float(p1.x), Float(p1.y)), color: color))
                }
            }
            for c in 0..<cols {
                let u = Double(c) / Double(cols - 1)
                for r in 0..<(rows - 1) {
                    let v0 = Double(r) / Double(rows - 1)
                    let v1 = Double(r + 1) / Double(rows - 1)
                    let p0 = slice.evaluatePoint(u: u, v: v0)
                    let p1 = slice.evaluatePoint(u: u, v: v1)
                    verts.append(LineVertexIn(pos: SIMD2(Float(p0.x), Float(p0.y)), color: color))
                    verts.append(LineVertexIn(pos: SIMD2(Float(p1.x), Float(p1.y)), color: color))
                }
            }
            if idx == state.activeSliceIndex {
                let handleR: Float = 0.015
                for pt in [slice.tl, slice.tr, slice.br, slice.bl] {
                    let cx = Float(pt.x), cy = Float(pt.y)
                    let box = [
                        SIMD2(cx - handleR, cy - handleR), SIMD2(cx + handleR, cy - handleR),
                        SIMD2(cx + handleR, cy + handleR), SIMD2(cx - handleR, cy + handleR),
                    ]
                    for i in 0..<4 {
                        verts.append(LineVertexIn(pos: box[i], color: activeColor))
                        verts.append(LineVertexIn(pos: box[(i + 1) % 4], color: activeColor))
                    }
                }
            }
        }

        if poly.count >= 3 {
            for i in poly.indices {
                let a = poly[i], b = poly[(i + 1) % poly.count]
                verts.append(LineVertexIn(pos: SIMD2(Float(a.x), Float(a.y)), color: maskColor))
                verts.append(LineVertexIn(pos: SIMD2(Float(b.x), Float(b.y)), color: maskColor))
            }
        }
        return verts
    }

    private func makeUniforms(opacity: Float, poly: [Vec2D]) -> SliceUniforms {
        var u = SliceUniforms(
            opacity: opacity,
            blendLeft: Float(state.edgeBlend.left),
            blendRight: Float(state.edgeBlend.right),
            blendTop: Float(state.edgeBlend.top),
            blendBottom: Float(state.edgeBlend.bottom),
            blendGamma: Float(max(1.0, state.edgeBlend.gamma)),
            maskEnabled: state.mask.enabled ? 1 : 0,
            maskInverted: state.mask.inverted ? 1 : 0,
            maskFeather: Float(max(0.001, state.mask.feather)),
            polyCount: Int32(min(poly.count, 64))
        )
        withUnsafeMutablePointer(to: &u.polyPairs) { rawPtr in
            let floats = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: SIMD4<Float>.self)
            let count = min(poly.count, 64)
            var i = 0
            while i < count {
                let p0 = poly[i]
                let p1 = (i + 1 < count) ? poly[i + 1] : Vec2D.zero
                floats[i / 2] = SIMD4(Float(p0.x), Float(p0.y), Float(p1.x), Float(p1.y))
                i += 2
            }
        }
        return u
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float2 pos;
        float2 texUV;
        float2 localUV;
    };

    struct LineVertexIn {
        float2 pos;
        float4 color;
    };

    struct SliceUniforms {
        float opacity;
        float blendLeft;
        float blendRight;
        float blendTop;
        float blendBottom;
        float blendGamma;
        int maskEnabled;
        int maskInverted;
        float maskFeather;
        int polyCount;
        float pad0;
        float pad1;
        float4 polyPairs[32];
    };

    struct SliceV {
        float4 position [[position]];
        float2 texUV;
        float2 localUV;
        float2 normPos;
    };

    struct LineV {
        float4 position [[position]];
        float4 color;
    };

    vertex SliceV surfaceSliceVS(uint vid [[vertex_id]], constant VertexIn* verts [[buffer(0)]]) {
        VertexIn v = verts[vid];
        SliceV o;
        o.position = float4(v.pos.x * 2.0 - 1.0, 1.0 - v.pos.y * 2.0, 0.0, 1.0);
        o.texUV = v.texUV;
        o.localUV = v.localUV;
        o.normPos = v.pos;
        return o;
    }

    static float rampEdge(float dist, float width, float invGamma) {
        if (width <= 0.0005) return 1.0;
        float t = clamp(dist / width, 0.0, 1.0);
        float s = t * t * (3.0 - 2.0 * t);
        return pow(s, invGamma);
    }

    static float2 polyVertex(constant SliceUniforms& u, int idx) {
        float4 pair = u.polyPairs[idx >> 1];
        return (idx & 1) == 0 ? pair.xy : pair.zw;
    }

    static float evaluateMask(constant SliceUniforms& u, float2 p) {
        if (u.maskEnabled == 0 || u.polyCount < 3) return 1.0;
        bool inside = false;
        float minDistSq = 1e9;
        int n = min(u.polyCount, 64);
        int j = n - 1;
        for (int i = 0; i < n; ++i) {
            float2 a = polyVertex(u, i);
            float2 b = polyVertex(u, j);
            if ((a.y > p.y) != (b.y > p.y)) {
                float dy = (b.y - a.y);
                float xCross = (b.x - a.x) * (p.y - a.y) / (abs(dy) < 1e-6 ? 1e-6 : dy) + a.x;
                if (p.x < xCross) inside = !inside;
            }
            float2 ab = b - a;
            float lenSq = dot(ab, ab);
            float t = lenSq > 1e-7 ? clamp(dot(p - a, ab) / lenSq, 0.0, 1.0) : 0.0;
            float2 d = p - (a + t * ab);
            minDistSq = min(minDistSq, dot(d, d));
            j = i;
        }
        float dist = sqrt(minDistSq);
        float signedD = inside ? dist : -dist;
        float hf = max(0.001, u.maskFeather * 0.5);
        float raw = clamp((signedD + hf) / (2.0 * hf), 0.0, 1.0);
        float smooth = raw * raw * (3.0 - 2.0 * raw);
        return u.maskInverted != 0 ? (1.0 - smooth) : smooth;
    }

    fragment float4 surfaceSliceFS(SliceV in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   constant SliceUniforms& u [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float4 c = tex.sample(s, in.texUV);
        float invG = 1.0 / max(1.0, u.blendGamma);
        float edge = rampEdge(in.localUV.x, u.blendLeft, invG)
                   * rampEdge(1.0 - in.localUV.x, u.blendRight, invG)
                   * rampEdge(in.localUV.y, u.blendTop, invG)
                   * rampEdge(1.0 - in.localUV.y, u.blendBottom, invG);
        float mask = evaluateMask(u, in.normPos);
        float alpha = c.a * u.opacity * edge * mask;
        return float4(c.rgb, alpha);
    }

    fragment float4 surfaceGridFillFS(SliceV in [[stage_in]],
                                      constant SliceUniforms& u [[buffer(0)]]) {
        int gx = int(floor(in.localUV.x * 8.0));
        int gy = int(floor(in.localUV.y * 8.0));
        float3 base = ((gx + gy) & 1) == 0 ? float3(0.08, 0.10, 0.14) : float3(0.12, 0.16, 0.22);
        float invG = 1.0 / max(1.0, u.blendGamma);
        float edge = rampEdge(in.localUV.x, u.blendLeft, invG)
                   * rampEdge(1.0 - in.localUV.x, u.blendRight, invG)
                   * rampEdge(in.localUV.y, u.blendTop, invG)
                   * rampEdge(1.0 - in.localUV.y, u.blendBottom, invG);
        float mask = evaluateMask(u, in.normPos);
        return float4(base, u.opacity * edge * mask);
    }

    vertex LineV surfaceLineVS(uint vid [[vertex_id]], constant LineVertexIn* verts [[buffer(0)]]) {
        LineVertexIn v = verts[vid];
        LineV o;
        o.position = float4(v.pos.x * 2.0 - 1.0, 1.0 - v.pos.y * 2.0, 0.0, 1.0);
        o.color = v.color;
        return o;
    }

    fragment float4 surfaceLineFS(LineV in [[stage_in]]) {
        return in.color;
    }
    """
}
