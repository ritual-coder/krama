import Foundation
import KramaCore
import Metal
import simd

/// Spatial **Merge 3D** node (`merge3d`): combines multiple 3D geometry sources
/// (`Shape 3D`, `Model 3D`, `Text 3D`, `Clone`, `Array 3D`, `Particles 3D`, `Gaussian Splat`,
/// and nested `Merge 3D` nodes) into a single `.geometry` stream (`geo`).
///
/// - Wired into `Render 3D`: passes every upstream live `Model3DNode` (preserving per-model
///   PBR materials, textures, GPU instancing, particles, and transforms) and every `SplatNode`
///   directly to the renderer with zero CPU mesh-copy overhead.
/// - Wired into `Clone`, `Array 3D`, `Draft`, or `Stage`: lazily bakes all upstream meshes
///   (with each model's transform + this node's optional group transform) into one combined
///   `ModelSceneData`.
@MainActor
public final class Merge3DNode: CanvasNode, GeometryProvidingNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["geometry"]

    public static let defaultParams: [String: ParamValue] = [
        "visible": .bool(true),
        "center_pivot": .bool(false),
        "pos_x": .float(0.0),
        "pos_y": .float(0.0),
        "pos_z": .float(0.0),
        "rot_x": .float(0.0),
        "rot_y": .float(0.0),
        "rot_z": .float(0.0),
        "scale": .float(1.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String? = "Merge · Empty"
    public private(set) var stageRevision: UInt64 = 1
    public private(set) var outputGeometryRevision: UInt64 = Model3DNode.nextGeometryRevision()

    private let context: RenderContext
    private lazy var previewRenderer: SatinStageRenderer = SatinStageRenderer(
        context: context,
        sampleCount: 1,
        enableAOVs: false,
        alphaOit: false
    )

    private var sourceModels: [Model3DNode] = []
    private var sourceSplats: [SplatNode] = []
    private var sourceRaymarches: [RaymarchNode] = []
    private var lastInputHash: Int = 0
    private var dirty = true

    // Cached baked mesh for downstream GeometryInputNode consumers (Clone, Array3D, Draft, Stage)
    private var cachedBakedGeometry: ModelSceneData?
    private var bakedGeometryDirty = true

    // Parameters
    public private(set) var visible: Bool = true
    private var centerPivot: Bool = false
    private var posX: Double = 0
    private var posY: Double = 0
    private var posZ: Double = 0
    private var rotX: Double = 0
    private var rotY: Double = 0
    private var rotZ: Double = 0
    private var uniformScale: Double = 1.0

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 320, height: 180)
        updateStatusBadge()
    }

    /// Live upstream models exposed to `Render3DNode` (empty when `visible == false`).
    public var mergedModels: [Model3DNode] {
        visible ? sourceModels : []
    }

    /// Live upstream Gaussian splats exposed to `Render3DNode` (empty when `visible == false`).
    public var mergedSplats: [SplatNode] {
        visible ? sourceSplats : []
    }

    /// Live upstream Raymarch SDF nodes exposed to `Render3DNode` (empty when `visible == false`).
    public var mergedRaymarches: [RaymarchNode] {
        visible ? sourceRaymarches : []
    }

    /// True if any visible child model, splat, or raymarch node is continuously animating.
    public var isStageAnimated: Bool {
        guard visible else { return false }
        return sourceModels.contains(where: \.needsStageRender)
            || sourceSplats.contains(where: \.isStageAnimated)
            || sourceRaymarches.contains(where: \.isStageAnimated)
    }

    public var needsRender: Bool {
        dirty || isStageAnimated
    }

    /// Updates the resolved upstream models, splats, and raymarch nodes connected to this `Merge 3D` node.
    public func setMergedInputs(models: [Model3DNode], splats: [SplatNode], raymarches: [RaymarchNode] = []) {
        var hasher = Hasher()
        hasher.combine(models.count)
        for m in models {
            hasher.combine(m.id)
            hasher.combine(m.visible)
            hasher.combine(m.outputGeometryRevision)
            hasher.combine(m.posX)
            hasher.combine(m.posY)
            hasher.combine(m.posZ)
            hasher.combine(m.rotX)
            hasher.combine(m.rotY)
            hasher.combine(m.rotZ)
            hasher.combine(m.uniformScale)
            hasher.combine(m.scaleX)
            hasher.combine(m.scaleY)
            hasher.combine(m.scaleZ)
            hasher.combine(m.materialOverride?.revision ?? 0)
        }
        hasher.combine(splats.count)
        for s in splats {
            hasher.combine(s.id)
            hasher.combine(s.stageRevision)
        }
        hasher.combine(raymarches.count)
        for r in raymarches {
            hasher.combine(r.id)
            hasher.combine(r.stageRevision)
        }
        let nextHash = hasher.finalize()
        sourceModels = models
        sourceSplats = splats
        sourceRaymarches = raymarches
        if nextHash != lastInputHash {
            lastInputHash = nextHash
            stageRevision &+= 1
            outputGeometryRevision = Model3DNode.nextGeometryRevision()
            bakedGeometryDirty = true
            dirty = true
            updateStatusBadge()
        }
    }

    /// Lazily bakes all visible upstream meshes (plus this node's group transform) into one `ModelSceneData`
    /// so downstream mesh consumers (`Clone`, `Array 3D`, `Draft`, `Stage`) can consume `merge3d:geo`.
    public var outputGeometry: ModelSceneData {
        if !bakedGeometryDirty, let cached = cachedBakedGeometry {
            return cached
        }
        let baked = buildMergedSceneData()
        cachedBakedGeometry = baked
        bakedGeometryDirty = false
        return baked
    }

    private func groupTransformMatrix() -> simd_float4x4 {
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(Float(posX), Float(posY), Float(posZ), 1)
        let r = Model3DNode.eulerMatrix(rxDeg: Float(rotX), ryDeg: Float(rotY), rzDeg: Float(rotZ))
        let s = Float(max(0.001, uniformScale))
        let sm = simd_float4x4(diagonal: SIMD4(s, s, s, 1))
        return t * r * sm
    }

    private func buildMergedSceneData() -> ModelSceneData {
        let activeModels = visible ? sourceModels.filter(\.visible) : []
        guard !activeModels.isEmpty else {
            return ModelSceneData(
                vertices: [],
                indices: [],
                quadEdgeIndices: [],
                submeshes: [],
                materials: [ModelMaterial(name: "Merge 3D")],
                minBounds: SIMD3(-0.5, -0.5, -0.5),
                maxBounds: SIMD3(0.5, 0.5, 0.5),
                formatLabel: "Merge 3D"
            )
        }

        let groupMat = groupTransformMatrix()
        var outVerts: [ModelVertex] = []
        var outIndices: [UInt32] = []
        var outQuadEdges: [UInt32] = []
        var outSubmeshes: [ModelSubmesh] = []
        var outMaterials: [ModelMaterial] = []

        for model in activeModels {
            let src = model.outputGeometry
            guard !src.vertices.isEmpty, !src.indices.isEmpty else { continue }
            let transform = groupMat * model.normalizedModelMatrix(includeTransform: true, includeTranslation: true)
            let baseVertex = UInt32(outVerts.count)
            let baseIndex = outIndices.count
            let baseMatIndex = outMaterials.count

            let c0 = SIMD3<Float>(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z)
            let c1 = SIMD3<Float>(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z)
            let c2 = SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
            let nMat = simd_float3x3(simd_cross(c1, c2), simd_cross(c2, c0), simd_cross(c0, c1))

            for v in src.vertices {
                let p4 = transform * SIMD4(v.position.x, v.position.y, v.position.z, 1)
                let rn = nMat * SIMD3(v.normal.x, v.normal.y, v.normal.z)
                let nn = simd_length(rn) > 1e-6 ? simd_normalize(rn) : SIMD3<Float>(0, 1, 0)
                outVerts.append(ModelVertex(
                    position: SIMD3(p4.x, p4.y, p4.z),
                    normal: nn,
                    uv: v.uv,
                    color: v.color,
                    hasVertexColor: v.normal.w > 0.5
                ))
            }
            for idx in src.indices {
                outIndices.append(baseVertex + idx)
            }
            for e in src.quadEdgeIndices {
                outQuadEdges.append(baseVertex + e)
            }
            if src.materials.isEmpty {
                outMaterials.append(ModelMaterial(name: "Merge 3D"))
            } else {
                outMaterials.append(contentsOf: src.materials)
            }
            if src.submeshes.isEmpty {
                outSubmeshes.append(ModelSubmesh(
                    indexOffset: baseIndex,
                    indexCount: src.indices.count,
                    materialIndex: baseMatIndex
                ))
            } else {
                for sub in src.submeshes {
                    outSubmeshes.append(ModelSubmesh(
                        indexOffset: baseIndex + sub.indexOffset,
                        indexCount: sub.indexCount,
                        materialIndex: baseMatIndex + max(0, sub.materialIndex)
                    ))
                }
            }
        }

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
            submeshes: outSubmeshes,
            materials: outMaterials.isEmpty ? [ModelMaterial(name: "Merge 3D")] : outMaterials,
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: "Merge 3D"
        )
    }

    private func updateStatusBadge() {
        if !visible {
            statusBadge = "Merge · Hidden"
            return
        }
        let mCount = sourceModels.count
        let sCount = sourceSplats.count
        let rCount = sourceRaymarches.count
        let total = mCount + sCount + rCount
        if total == 0 {
            statusBadge = "Merge · Empty"
        } else {
            var parts: [String] = []
            if mCount > 0 { parts.append("\(mCount)m") }
            if sCount > 0 { parts.append("\(sCount)s") }
            if rCount > 0 { parts.append("\(rCount)sdf") }
            statusBadge = "Merge · " + parts.joined(separator: " + ")
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("visible", .bool, "Enable or hide all geometries inside this Merge 3D group", group: "Merge 3D"),
            ParamSpec("center_pivot", .bool, "Recenter combined baked mesh around (0, 0, 0) for downstream Clone / Array / Draft", group: "Merge 3D"),
            ParamSpec("pos_x", .number(-50.0...50.0), "Group X offset for baked output geometry", group: "Baked Transform", step: 0.05),
            ParamSpec("pos_y", .number(-50.0...50.0), "Group Y offset for baked output geometry", group: "Baked Transform", step: 0.05),
            ParamSpec("pos_z", .number(-50.0...50.0), "Group Z offset for baked output geometry", group: "Baked Transform", step: 0.05),
            ParamSpec("rot_x", .number(-360.0...360.0), "Group X rotation (degrees) for baked output geometry", group: "Baked Transform", step: 1.0),
            ParamSpec("rot_y", .number(-360.0...360.0), "Group Y rotation (degrees) for baked output geometry", group: "Baked Transform", step: 1.0),
            ParamSpec("rot_z", .number(-360.0...360.0), "Group Z rotation (degrees) for baked output geometry", group: "Baked Transform", step: 1.0),
            ParamSpec("scale", .number(0.01...20.0), "Uniform group scale for baked output geometry", group: "Baked Transform", step: 0.05),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "visible": .bool(visible)
        case "center_pivot": .bool(centerPivot)
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "pos_z": .float(posZ)
        case "rot_x": .float(rotX)
        case "rot_y": .float(rotY)
        case "rot_z": .float(rotZ)
        case "scale": .float(uniformScale)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("visible", .bool(let b)): visible = b
        case ("center_pivot", .bool(let b)): centerPivot = b
        case ("pos_x", .float(let v)): posX = v
        case ("pos_y", .float(let v)): posY = v
        case ("pos_z", .float(let v)): posZ = v
        case ("rot_x", .float(let v)): rotX = v
        case ("rot_y", .float(let v)): rotY = v
        case ("rot_z", .float(let v)): rotZ = v
        case ("scale", .float(let v)): uniformScale = max(0.01, v)
        default: return
        }
        stageRevision &+= 1
        outputGeometryRevision = Model3DNode.nextGeometryRevision()
        bakedGeometryDirty = true
        dirty = true
        updateStatusBadge()
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let dst = outputTexture else { return }
        dirty = false
        var cam = Stage3DCamera()
        cam.yaw = 28
        cam.pitch = 20
        cam.distance = 3.6
        let opts = SatinStageOptions(
            shadows: false,
            ibl: false,
            studioFloor: false,
            showSkybox: false,
            exposure: 1.0,
            tonemapMode: .aces,
            bloom: false
        )
        previewRenderer.render(
            models: mergedModels,
            splats: mergedSplats,
            raymarches: mergedRaymarches,
            lights: [],
            environment: nil,
            camera: cam,
            cameraOverride: nil,
            renderPass: "lit",
            showGrid: true,
            showAxes: true,
            backgroundHex: "#10141CFF",
            options: opts,
            fourView: false,
            into: dst,
            on: commandBuffer
        )
    }
}
