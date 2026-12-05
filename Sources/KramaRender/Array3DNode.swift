import Foundation
import KramaCore
import Metal
import simd

/// Procedural cumulative 3D geometry modifier (`Array 3D`) in the Patchbay **Spatial** category.
/// Applies bounding-box-aware relative offsets, constant offsets, cumulative step rotation & scale,
/// optional Start/End Cap meshes, center pivot, spatial-hash seam vertex welding, and cumulative UV
/// offsets, baking the result into a single unified mesh (`ModelSceneData`).
@MainActor
public final class Array3DNode: Model3DNode, GeometryInputNode {
    public static let geometryInputPortNames: [String] = ["geometry", "start_cap", "end_cap"]

    public static let defaultParams: [String: ParamValue] = [
        "count": .float(5),
        "rel_offset_x": .float(1.0),
        "rel_offset_y": .float(0.0),
        "rel_offset_z": .float(0.0),
        "const_offset_x": .float(0.0),
        "const_offset_y": .float(0.0),
        "const_offset_z": .float(0.0),
        "step_rot_x": .float(0.0),
        "step_rot_y": .float(0.0),
        "step_rot_z": .float(0.0),
        "step_scale_x": .float(1.0),
        "step_scale_y": .float(1.0),
        "step_scale_z": .float(1.0),
        "center_pivot": .bool(false),
        "merge_vertices": .bool(false),
        "merge_distance": .float(0.001),
        "uv_offset_u": .float(0.0),
        "uv_offset_v": .float(0.0),
        "base_color": .string("#E6E9EF"),
        "metallic": .float(0.15),
        "roughness": .float(0.42),
        "emissive": .string("#000000"),
        "emissive_strength": .float(0.0),
        "ibl_intensity": .float(1.0),
        "visible": .bool(true),
    ]

    private var count: Int = 5
    private var relOffsetX: Double = 1.0
    private var relOffsetY: Double = 0.0
    private var relOffsetZ: Double = 0.0
    private var constOffsetX: Double = 0.0
    private var constOffsetY: Double = 0.0
    private var constOffsetZ: Double = 0.0
    private var stepRotX: Double = 0.0
    private var stepRotY: Double = 0.0
    private var stepRotZ: Double = 0.0
    private var stepScaleX: Double = 1.0
    private var stepScaleY: Double = 1.0
    private var stepScaleZ: Double = 1.0
    private var centerPivot: Bool = false
    private var mergeVertices: Bool = false
    private var mergeDistance: Double = 0.001
    private var uvOffsetU: Double = 0.0
    private var uvOffsetV: Double = 0.0

    private var sourceMesh: ModelSceneData
    private var sourceRevision: UInt64 = 0
    private var startCapMesh: ModelSceneData?
    private var startCapRevision: UInt64 = 0
    private var endCapMesh: ModelSceneData?
    private var endCapRevision: UInt64 = 0

    public init(id: NodeID, context: RenderContext) throws {
        let defaultBox = ProceduralMeshBuilder.build(ProceduralMeshBuilder.Spec())
        self.sourceMesh = defaultBox
        let initialMerged = Self.buildMergedMesh(
            source: defaultBox, startCap: nil, endCap: nil,
            count: 5, relOffset: SIMD3(1, 0, 0), constOffset: .zero,
            stepRot: .zero, stepScale: SIMD3(1, 1, 1),
            centerPivot: false, mergeVertices: false, mergeDistance: 0.001,
            uvOffset: .zero
        )
        try super.init(id: id, scene: initialMerged, url: URL(fileURLWithPath: "/procedural/array3d"), context: context)
        self.autoCenter = false
        self.doubleSided = false
    }

    public override var statusBadge: String? {
        let tris = scene.triangleCount
        let triLabel = tris >= 1000 ? String(format: "%.1fK△", Double(tris) / 1000.0) : "\(tris)△"
        return "Array 3D ×\(count) · \(triLabel)"
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        var changed = false
        if let src = geometries["geometry"] {
            if src.revision != sourceRevision {
                sourceMesh = src.scene
                sourceRevision = src.revision
                changed = true
            }
        } else if sourceRevision != 0 {
            sourceMesh = ProceduralMeshBuilder.build(ProceduralMeshBuilder.Spec())
            sourceRevision = 0
            changed = true
        }

        if let sc = geometries["start_cap"] {
            if sc.revision != startCapRevision {
                startCapMesh = sc.scene
                startCapRevision = sc.revision
                changed = true
            }
        } else if startCapMesh != nil {
            startCapMesh = nil
            startCapRevision = 0
            changed = true
        }

        if let ec = geometries["end_cap"] {
            if ec.revision != endCapRevision {
                endCapMesh = ec.scene
                endCapRevision = ec.revision
                changed = true
            }
        } else if endCapMesh != nil {
            endCapMesh = nil
            endCapRevision = 0
            changed = true
        }

        if changed {
            rebuildMergedMesh()
        }
    }

    public override var paramSpecs: [ParamSpec] {
        [
            ParamSpec("count", .number(1...1000), "Number of cumulative copies (1 to 1000)", group: "Array", step: 1),
            ParamSpec("rel_offset_x", .number(-10.0...10.0), "Relative X offset × bounding box width (1.0 = flush)", group: "Array", step: 0.01),
            ParamSpec("rel_offset_y", .number(-10.0...10.0), "Relative Y offset × bounding box height", group: "Array", step: 0.01),
            ParamSpec("rel_offset_z", .number(-10.0...10.0), "Relative Z offset × bounding box depth", group: "Array", step: 0.01),
            ParamSpec("const_offset_x", .number(-100.0...100.0), "Fixed world-space X gap per step", group: "Array", step: 0.01),
            ParamSpec("const_offset_y", .number(-100.0...100.0), "Fixed world-space Y gap per step", group: "Array", step: 0.01),
            ParamSpec("const_offset_z", .number(-100.0...100.0), "Fixed world-space Z gap per step", group: "Array", step: 0.01),
            ParamSpec("step_rot_x", .number(-360.0...360.0), "Cumulative X rotation per copy (degrees)", group: "Array", step: 0.5),
            ParamSpec("step_rot_y", .number(-360.0...360.0), "Cumulative Y rotation per copy (degrees)", group: "Array", step: 0.5),
            ParamSpec("step_rot_z", .number(-360.0...360.0), "Cumulative Z rotation per copy (degrees)", group: "Array", step: 0.5),
            ParamSpec("step_scale_x", .number(0.01...5.0), "Cumulative X scale multiplier per copy", group: "Array", step: 0.01),
            ParamSpec("step_scale_y", .number(0.01...5.0), "Cumulative Y scale multiplier per copy", group: "Array", step: 0.01),
            ParamSpec("step_scale_z", .number(0.01...5.0), "Cumulative Z scale multiplier per copy", group: "Array", step: 0.01),
            ParamSpec("center_pivot", .bool, "Recenter the final merged mesh around (0, 0, 0)", group: "Array"),
            ParamSpec("merge_vertices", .bool, "Weld touching vertices between adjacent copies", group: "Array"),
            ParamSpec("merge_distance", .number(0.0...1.0), "Vertex weld threshold distance when Merge Vertices is enabled", group: "Array", step: 0.001),
            ParamSpec("uv_offset_u", .number(-1.0...1.0), "Cumulative U texture offset per copy", group: "Array", step: 0.01),
            ParamSpec("uv_offset_v", .number(-1.0...1.0), "Cumulative V texture offset per copy", group: "Array", step: 0.01),

            // Transform
            ParamSpec("pos_x", .number(-20...20), "Object X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "Object Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "Object Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "Object X rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Object Y rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Object Z rotation", group: "Transform", step: 0.1, unbounded: true),

            // Material
            ParamSpec("base_color", .color, "Base albedo tint (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic factor", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive color (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("emissive_strength", .number(0...5), "Emissive intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "Studio IBL ambient reflection strength", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show this Array 3D node in Render 3D / 3D Stage", group: "Material"),
        ]
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "count": .float(Double(count))
        case "rel_offset_x": .float(relOffsetX)
        case "rel_offset_y": .float(relOffsetY)
        case "rel_offset_z": .float(relOffsetZ)
        case "const_offset_x": .float(constOffsetX)
        case "const_offset_y": .float(constOffsetY)
        case "const_offset_z": .float(constOffsetZ)
        case "step_rot_x": .float(stepRotX)
        case "step_rot_y": .float(stepRotY)
        case "step_rot_z": .float(stepRotZ)
        case "step_scale_x": .float(stepScaleX)
        case "step_scale_y": .float(stepScaleY)
        case "step_scale_z": .float(stepScaleZ)
        case "center_pivot": .bool(centerPivot)
        case "merge_vertices": .bool(mergeVertices)
        case "merge_distance": .float(mergeDistance)
        case "uv_offset_u": .float(uvOffsetU)
        case "uv_offset_v": .float(uvOffsetV)
        default: super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("count", .float(let v)): count = min(max(Int(v.rounded()), 1), 1000)
        case ("rel_offset_x", .float(let v)): relOffsetX = min(max(v, -10.0), 10.0)
        case ("rel_offset_y", .float(let v)): relOffsetY = min(max(v, -10.0), 10.0)
        case ("rel_offset_z", .float(let v)): relOffsetZ = min(max(v, -10.0), 10.0)
        case ("const_offset_x", .float(let v)): constOffsetX = min(max(v, -100.0), 100.0)
        case ("const_offset_y", .float(let v)): constOffsetY = min(max(v, -100.0), 100.0)
        case ("const_offset_z", .float(let v)): constOffsetZ = min(max(v, -100.0), 100.0)
        case ("step_rot_x", .float(let v)): stepRotX = min(max(v, -360.0), 360.0)
        case ("step_rot_y", .float(let v)): stepRotY = min(max(v, -360.0), 360.0)
        case ("step_rot_z", .float(let v)): stepRotZ = min(max(v, -360.0), 360.0)
        case ("step_scale_x", .float(let v)): stepScaleX = min(max(v, 0.01), 5.0)
        case ("step_scale_y", .float(let v)): stepScaleY = min(max(v, 0.01), 5.0)
        case ("step_scale_z", .float(let v)): stepScaleZ = min(max(v, 0.01), 5.0)
        case ("center_pivot", .bool(let b)): centerPivot = b
        case ("merge_vertices", .bool(let b)): mergeVertices = b
        case ("merge_distance", .float(let v)): mergeDistance = min(max(v, 0.0), 1.0)
        case ("uv_offset_u", .float(let v)): uvOffsetU = min(max(v, -1.0), 1.0)
        case ("uv_offset_v", .float(let v)): uvOffsetV = min(max(v, -1.0), 1.0)
        default:
            super.setParam(name, value)
            return
        }
        rebuildMergedMesh()
    }

    private func rebuildMergedMesh() {
        let merged = Self.buildMergedMesh(
            source: sourceMesh,
            startCap: startCapMesh,
            endCap: endCapMesh,
            count: count,
            relOffset: SIMD3(Float(relOffsetX), Float(relOffsetY), Float(relOffsetZ)),
            constOffset: SIMD3(Float(constOffsetX), Float(constOffsetY), Float(constOffsetZ)),
            stepRot: SIMD3(Float(stepRotX), Float(stepRotY), Float(stepRotZ)),
            stepScale: SIMD3(Float(stepScaleX), Float(stepScaleY), Float(stepScaleZ)),
            centerPivot: centerPivot,
            mergeVertices: mergeVertices,
            mergeDistance: Float(mergeDistance),
            uvOffset: SIMD2(Float(uvOffsetU), Float(uvOffsetV))
        )
        replaceScene(merged)
    }

    // MARK: - Single Merged Mesh Builder + Spatial-Hash Vertex Welding

    public static func buildMergedMesh(
        source: ModelSceneData,
        startCap: ModelSceneData?,
        endCap: ModelSceneData?,
        count: Int,
        relOffset: SIMD3<Float>,
        constOffset: SIMD3<Float>,
        stepRot: SIMD3<Float>,
        stepScale: SIMD3<Float>,
        centerPivot: Bool,
        mergeVertices: Bool,
        mergeDistance: Float,
        uvOffset: SIMD2<Float>
    ) -> ModelSceneData {
        let extent = source.maxBounds - source.minBounds
        let stepTranslation = SIMD3<Float>(
            relOffset.x * extent.x + constOffset.x,
            relOffset.y * extent.y + constOffset.y,
            relOffset.z * extent.z + constOffset.z
        )

        var stepT = matrix_identity_float4x4
        stepT.columns.3 = SIMD4(stepTranslation.x, stepTranslation.y, stepTranslation.z, 1)
        let stepR = Model3DNode.eulerMatrix(rxDeg: stepRot.x, ryDeg: stepRot.y, rzDeg: stepRot.z)
        let stepS = simd_float4x4(diagonal: SIMD4(stepScale.x, stepScale.y, stepScale.z, 1))
        let stepMatrix = stepT * stepR * stepS

        // Cap total baked vertices safely to ~1.5M so extreme high-poly × 1000 never OOMs.
        let maxVerts = 1_500_000
        let safeCount = max(1, min(count, max(1, maxVerts / max(1, source.vertices.count))))

        var outVerts: [ModelVertex] = []
        var outIndices: [UInt32] = []
        var outQuadEdges: [UInt32] = []
        outVerts.reserveCapacity(source.vertices.count * safeCount)
        outIndices.reserveCapacity(source.indices.count * safeCount)

        func appendMesh(_ mesh: ModelSceneData, transform: simd_float4x4, uvShift: SIMD2<Float>) {
            let base = UInt32(outVerts.count)
            let c0 = SIMD3<Float>(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z)
            let c1 = SIMD3<Float>(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z)
            let c2 = SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
            let nMat = simd_float3x3(simd_cross(c1, c2), simd_cross(c2, c0), simd_cross(c0, c1))
            for v in mesh.vertices {
                let p4 = transform * SIMD4(v.position.x, v.position.y, v.position.z, 1)
                let rn = nMat * SIMD3(v.normal.x, v.normal.y, v.normal.z)
                let nn = simd_length(rn) > 1e-6 ? simd_normalize(rn) : SIMD3<Float>(0, 1, 0)
                outVerts.append(ModelVertex(
                    position: SIMD3(p4.x, p4.y, p4.z),
                    normal: nn,
                    uv: v.uv + uvShift,
                    color: v.color,
                    hasVertexColor: v.normal.w > 0.5
                ))
            }
            for idx in mesh.indices {
                outIndices.append(base + idx)
            }
            for e in mesh.quadEdgeIndices {
                outQuadEdges.append(base + e)
            }
        }

        // Optional Start Cap (attached one inverse step before copy 0)
        if let startCap {
            let invStep = simd_inverse(stepMatrix)
            appendMesh(startCap, transform: invStep, uvShift: -uvOffset)
        }

        // Cumulative stepped copies
        var current = matrix_identity_float4x4
        for step in 0..<safeCount {
            let uvShift = uvOffset * Float(step)
            appendMesh(source, transform: current, uvShift: uvShift)
            current = current * stepMatrix
        }

        // Optional End Cap (attached right after the last copy)
        if let endCap {
            appendMesh(endCap, transform: current, uvShift: uvOffset * Float(safeCount))
        }

        // Optional spatial-hash vertex welding
        if mergeVertices && mergeDistance > 1e-6 && !outVerts.isEmpty {
            weldVertices(vertices: &outVerts, indices: &outIndices, quadEdges: &outQuadEdges, threshold: mergeDistance)
        }

        // Compute bounds and optionally center pivot around (0, 0, 0)
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in outVerts {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            minB = simd_min(minB, p)
            maxB = simd_max(maxB, p)
        }
        if outVerts.isEmpty {
            minB = SIMD3(-0.5, -0.5, -0.5)
            maxB = SIMD3(0.5, 0.5, 0.5)
        } else if centerPivot {
            let center = (minB + maxB) * 0.5
            for i in outVerts.indices {
                outVerts[i].position.x -= center.x
                outVerts[i].position.y -= center.y
                outVerts[i].position.z -= center.z
            }
            minB -= center
            maxB -= center
        }

        return ModelSceneData(
            vertices: outVerts,
            indices: outIndices,
            quadEdgeIndices: outQuadEdges,
            submeshes: [ModelSubmesh(indexOffset: 0, indexCount: outIndices.count, materialIndex: 0)],
            materials: source.materials.isEmpty ? [ModelMaterial(name: "Array 3D")] : [source.materials[0]],
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: "Array 3D"
        )
    }

    private struct GridCell: Hashable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    private static func weldVertices(
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32],
        threshold: Float
    ) {
        let cellSize = max(threshold, 1e-5)
        let threshSq = threshold * threshold
        var buckets: [GridCell: [UInt32]] = [:]
        var welded: [ModelVertex] = []
        var remap: [UInt32] = Array(repeating: 0, count: vertices.count)
        welded.reserveCapacity(vertices.count)

        for (origIdx, v) in vertices.enumerated() {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            let sx = Double(p.x / cellSize), sy = Double(p.y / cellSize), sz = Double(p.z / cellSize)
            guard sx.isFinite, sy.isFinite, sz.isFinite,
                  let cx = Int32(exactly: floor(sx)),
                  let cy = Int32(exactly: floor(sy)),
                  let cz = Int32(exactly: floor(sz)) else {
                remap[origIdx] = UInt32(welded.count)
                welded.append(v)
                continue
            }
            var found: UInt32?
            outer: for dx: Int32 in -1...1 {
                for dy: Int32 in -1...1 {
                    for dz: Int32 in -1...1 {
                        if let list = buckets[GridCell(x: cx + dx, y: cy + dy, z: cz + dz)] {
                            let vn = SIMD3<Float>(v.normal.x, v.normal.y, v.normal.z)
                            for cand in list {
                                let cv = welded[Int(cand)]
                                let cp = SIMD3<Float>(cv.position.x, cv.position.y, cv.position.z)
                                let cn = SIMD3<Float>(cv.normal.x, cv.normal.y, cv.normal.z)
                                // Require matching normals (dot >= 0.85) so hard cube/CAD edges are never welded into smooth blobs.
                                if simd_length_squared(p - cp) <= threshSq && simd_dot(vn, cn) >= 0.85 {
                                    found = cand
                                    break outer
                                }
                            }
                        }
                    }
                }
            }
            if let existing = found {
                remap[origIdx] = existing
            } else {
                let newIdx = UInt32(welded.count)
                welded.append(v)
                buckets[GridCell(x: cx, y: cy, z: cz), default: []].append(newIdx)
                remap[origIdx] = newIdx
            }
        }

        // Drop degenerate triangles collapsed by welding
        var newIndices: [UInt32] = []
        newIndices.reserveCapacity(indices.count)
        var i = 0
        while i + 2 < indices.count {
            let a = remap[Int(indices[i])]
            let b = remap[Int(indices[i + 1])]
            let c = remap[Int(indices[i + 2])]
            if a != b && b != c && c != a {
                newIndices.append(a); newIndices.append(b); newIndices.append(c)
            }
            i += 3
        }
        var newEdges: [UInt32] = []
        newEdges.reserveCapacity(quadEdges.count)
        var e = 0
        while e + 1 < quadEdges.count {
            let a = remap[Int(quadEdges[e])]
            let b = remap[Int(quadEdges[e + 1])]
            if a != b { newEdges.append(a); newEdges.append(b) }
            e += 2
        }

        vertices = welded
        indices = newIndices
        quadEdges = newEdges
    }
}
