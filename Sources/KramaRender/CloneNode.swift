import Foundation
import KramaCore
import Metal
import Satin
import simd

/// GPU hardware-instancing node (`InstancedMesh`: 1 base mesh + GPU compute-generated
/// `InstanceMatrixUniforms` & per-instance color `MTLBuffer`s) in the Patchbay **Spatial** category.
/// Supports 1 to 1,000,000+ copies in a single Metal draw call with `Grid`, `Line`, `Radial`,
/// `Scatter`, `On Target`, `Surface Scatter`, and `Poisson Surface` layouts, GPU-sampled
/// `position_map` / `scale_map` textures, and real-time GPU falloff shapes (`Sphere`, `Box`,
/// `Plane`, `Noise`) driving per-copy offset, rotation, scale, and color modifiers.
@MainActor
public final class CloneNode: Model3DNode, GeometryInputNode {
    public static let geometryInputPortNames: [String] = ["geometry", "target"]
    public static let textureInputPortNames: [String] = ["position_map", "scale_map", "baseColor", "normal", "roughness", "metallic", "emissive"]

    public enum CloneMode: String, CaseIterable, Sendable {
        case grid = "Grid"
        case line = "Line"
        case radial = "Radial"
        case scatter = "Scatter"
        case onTarget = "On Target"
        case surfaceScatter = "Surface Scatter"
        case poissonSurface = "Poisson Surface"

        var rawKind: UInt32 {
            switch self {
            case .grid: 0
            case .line: 1
            case .radial: 2
            case .scatter: 3
            case .onTarget: 4
            case .surfaceScatter: 5
            case .poissonSurface: 6
            }
        }
    }

    public enum FalloffShape: String, CaseIterable, Sendable {
        case none = "None"
        case sphere = "Sphere"
        case box = "Box"
        case plane = "Plane"
        case noise = "Noise"

        var rawKind: UInt32 {
            switch self {
            case .none: 0
            case .sphere: 1
            case .box: 2
            case .plane: 3
            case .noise: 4
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string(CloneMode.grid.rawValue),
        "count": .float(100),
        "count_x": .float(10),
        "count_y": .float(1),
        "count_z": .float(10),
        "spacing_x": .float(1.5),
        "spacing_y": .float(1.5),
        "spacing_z": .float(1.5),
        "scale_x": .float(1.0),
        "scale_y": .float(1.0),
        "scale_z": .float(1.0),
        "align_to_normal": .bool(false),
        "poisson_min_distance": .float(0.18),
        "pos_jitter_x": .float(0.0),
        "pos_jitter_y": .float(0.0),
        "pos_jitter_z": .float(0.0),
        "rot_jitter_x": .float(0.0),
        "rot_jitter_y": .float(0.0),
        "rot_jitter_z": .float(0.0),
        "scale_jitter": .float(0.0),
        "seed": .float(42),
        "pos_map_strength": .float(1.5),
        // Falloff
        "falloff_shape": .string(FalloffShape.sphere.rawValue),
        "falloff_center_x": .float(0.0),
        "falloff_center_y": .float(0.0),
        "falloff_center_z": .float(0.0),
        "falloff_radius": .float(4.0),
        "falloff_softness": .float(0.5),
        "falloff_invert": .bool(false),
        "falloff_noise_scale": .float(0.5),
        // Falloff Modifiers
        "falloff_offset_x": .float(0.0),
        "falloff_offset_y": .float(0.0),
        "falloff_offset_z": .float(0.0),
        "falloff_rot_x": .float(0.0),
        "falloff_rot_y": .float(0.0),
        "falloff_rot_z": .float(0.0),
        "falloff_scale": .float(0.0),
        "falloff_scale_x": .float(0.0),
        "falloff_scale_y": .float(0.0),
        "falloff_scale_z": .float(0.0),
        "falloff_color": .string("#FF6B35"),
        "falloff_color_amount": .float(0.0),
        // Material
        "base_color": .string("#E6E9EF"),
        "metallic": .float(0.15),
        "roughness": .float(0.42),
        "emissive": .string("#000000"),
        "emissive_strength": .float(0.0),
        "ibl_intensity": .float(1.0),
        "visible": .bool(true),
    ]

    // Layout & Jitter state
    public private(set) var mode: CloneMode = .grid
    private var totalCount: Int = 100
    private var countX: Int = 10
    private var countY: Int = 1
    private var countZ: Int = 10
    private var spacingX: Double = 1.5
    private var spacingY: Double = 1.5
    private var spacingZ: Double = 1.5
    private var baseScaleX: Double = 1.0
    private var baseScaleY: Double = 1.0
    private var baseScaleZ: Double = 1.0
    private var alignToNormal: Bool = false
    private var poissonMinDistance: Double = 0.18
    private var posJitterX: Double = 0.0
    private var posJitterY: Double = 0.0
    private var posJitterZ: Double = 0.0
    private var rotJitterX: Double = 0.0
    private var rotJitterY: Double = 0.0
    private var rotJitterZ: Double = 0.0
    private var scaleJitter: Double = 0.0
    private var seed: Int = 42

    // Falloff & Falloff Modifier state
    public private(set) var falloffShape: FalloffShape = .sphere
    private var falloffCenterX: Double = 0.0
    private var falloffCenterY: Double = 0.0
    private var falloffCenterZ: Double = 0.0
    private var falloffRadius: Double = 4.0
    private var falloffSoftness: Double = 0.5
    private var falloffInvert: Bool = false
    private var falloffNoiseScale: Double = 0.5
    private var falloffOffsetX: Double = 0.0
    private var falloffOffsetY: Double = 0.0
    private var falloffOffsetZ: Double = 0.0
    private var falloffRotX: Double = 0.0
    private var falloffRotY: Double = 0.0
    private var falloffRotZ: Double = 0.0
    private var falloffScaleUniform: Double = 0.0
    private var falloffScaleX: Double = 0.0
    private var falloffScaleY: Double = 0.0
    private var falloffScaleZ: Double = 0.0
    private var falloffColorHex: String = "#FF6B35"
    private var falloffColorAmount: Double = 0.0

    // Geometry / Target state
    private var sourceGeoRevision: UInt64 = 0
    private var targetGeo: ModelSceneData?
    private var targetGeoRevision: UInt64 = 0
    public private(set) var activeInstanceCount: Int = 100

    // GPU Compute Pipeline & Buffers (Particles3DNode / Satin FlockingRenderer pattern)
    private static var cachedPipelines: [ObjectIdentifier: MTLComputePipelineState] = [:]
    private static var cachedFallbackTextures: [ObjectIdentifier: MTLTexture] = [:]

    private let computePipeline: MTLComputePipelineState
    private let fallbackTexture: MTLTexture

    /// Compute-updated Satin `InstanceMatrixUniforms[]` buffer (zero CPU readback).
    public private(set) var satinInstanceUniformsBuffer: MTLBuffer?
    /// Compute-updated per-instance linear RGBA tint buffer (`SIMD4<Float>[]`, bound at `VertexBufferColor` with `.perInstance`).
    public private(set) var satinInstanceColorBuffer: MTLBuffer?
    /// Compute-updated picking buffer (`GPUInstanceData[]`, capped at 65,536 for picking).
    private var pickInstanceBuffer: MTLBuffer?
    private var allocatedInstanceCapacity: Int = 0
    private var allocatedPickCapacity: Int = 0
    /// Incremented only when `satinInstanceUniformsBuffer` or `satinInstanceColorBuffer` is reallocated.
    internal private(set) var gpuBufferGeneration: UInt64 = 1

    /// Uploaded target vertices or surface samples (`GPUCloneSourceSample[]`) for `On Target` / `Surface Scatter` / `Poisson Surface`.
    private var sourceSampleBuffer: MTLBuffer?
    private var sourceSampleCount: Int = 0
    private var sourceSampleBounds: (min: SIMD3<Float>, max: SIMD3<Float>)?
    private var sourceSamplesDirty: Bool = true

    private var computeDirty: Bool = true
    private var needsResetPrevious: Bool = true
    private var lastParentModelMatrix: simd_float4x4?

    private static let maxPickInstances = 65_536

    // MARK: - GPU Structs (16-byte aligned, exact match with Metal shader)

    private struct GPUCloneSourceSample {
        var posAndU: SIMD4<Float>
        var normalAndV: SIMD4<Float>
    }

    private struct GPUCloneUniforms {
        var parentModelMatrix: simd_float4x4
        var countsAndMode: SIMD4<UInt32>        // (activeCount, modeRaw, countX, countY)
        var gridZAndFlags: SIMD4<UInt32>        // (countZ, seed, alignToNormal, sourceSampleCount)
        var mapAndResetFlags: SIMD4<UInt32>     // (hasPositionMap, hasScaleMap, resetPrevious, pickBufferCount)
        var spacingAndPosMap: SIMD4<Float>      // (spacingX, spacingY, spacingZ, posMapStrength)
        var baseScaleAndJitter: SIMD4<Float>    // (baseScaleX, baseScaleY, baseScaleZ, scaleJitter)
        var posJitter: SIMD4<Float>             // (posJitterX, posJitterY, posJitterZ, 0)
        var rotJitter: SIMD4<Float>             // (rotJitterX, rotJitterY, rotJitterZ, 0)
        var falloffParams: SIMD4<Float>         // (shapeRaw, radius, softness, invert)
        var falloffCenterAndNoise: SIMD4<Float> // (centerX, centerY, centerZ, noiseScale)
        var falloffOffset: SIMD4<Float>         // (offsetX, offsetY, offsetZ, 0)
        var falloffRot: SIMD4<Float>            // (rotX, rotY, rotZ, 0)
        var falloffScale: SIMD4<Float>          // (scaleX, scaleY, scaleZ, uniformScale)
        var falloffColorAndAmount: SIMD4<Float> // (linearR, linearG, linearB, colorAmount)
    }

    public init(id: NodeID, context: RenderContext) throws {
        var boxSpec = ProceduralMeshBuilder.Spec()
        boxSpec.shape = .box
        boxSpec.boxW = 0.6
        boxSpec.boxH = 0.6
        boxSpec.boxD = 0.6
        let fallbackScene = ProceduralMeshBuilder.build(boxSpec)
        self.computePipeline = try Self.pipeline(for: context.device)
        self.fallbackTexture = try Self.fallbackMapTexture(for: context.device)
        try super.init(id: id, scene: fallbackScene, url: URL(fileURLWithPath: "/procedural/clone"), context: context)
        self.autoCenter = false
        self.doubleSided = false
        self.posMapStrength = 1.5
        refreshLayoutMetadata(rebuildSourceSamples: true)
    }

    public override var statusBadge: String? {
        let label = activeInstanceCount >= 1000
            ? String(format: "%.1fK×", Double(activeInstanceCount) / 1000.0)
            : "\(activeInstanceCount)×"
        return "Clone · \(mode.rawValue) · \(label)"
    }

    public override var needsRender: Bool {
        computeDirty || super.needsRender
    }

    public override var needsStageRender: Bool {
        computeDirty || super.needsStageRender
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        var needsLayoutUpdate = false
        var needsSampleRebuild = false
        if let src = geometries["geometry"] {
            if src.revision != sourceGeoRevision {
                sourceGeoRevision = src.revision
                replaceScene(src.scene)
                needsLayoutUpdate = true
            }
        } else if sourceGeoRevision != 0 {
            sourceGeoRevision = 0
            var boxSpec = ProceduralMeshBuilder.Spec()
            boxSpec.boxW = 0.6; boxSpec.boxH = 0.6; boxSpec.boxD = 0.6
            replaceScene(ProceduralMeshBuilder.build(boxSpec))
            needsLayoutUpdate = true
        }

        if let tgt = geometries["target"] {
            if tgt.revision != targetGeoRevision {
                targetGeo = tgt.scene
                targetGeoRevision = tgt.revision
                needsLayoutUpdate = true
                needsSampleRebuild = true
            }
        } else if targetGeo != nil {
            targetGeo = nil
            targetGeoRevision = 0
            needsLayoutUpdate = true
            needsSampleRebuild = true
        }

        if needsLayoutUpdate {
            refreshLayoutMetadata(rebuildSourceSamples: needsSampleRebuild)
        }
    }

    public override var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            ParamSpec("mode", .choice(CloneMode.allCases.map(\.rawValue)),
                      "Instancing layout: Grid, Line, Radial, Scatter, On Target, Surface Scatter, or Poisson Surface", group: "Clone"),
        ]
        if mode == .grid {
            specs += [
                ParamSpec("count_x", .number(1...1000), "Grid instances along X", group: "Clone", step: 1),
                ParamSpec("count_y", .number(1...1000), "Grid instances along Y", group: "Clone", step: 1),
                ParamSpec("count_z", .number(1...1000), "Grid instances along Z", group: "Clone", step: 1),
            ]
        } else {
            specs += [
                ParamSpec("count", .number(1...1_000_000), "Total GPU instance count (1 to 1,000,000)", group: "Clone", step: 1),
            ]
        }
        specs += [
            ParamSpec("spacing_x", .number(0.0...100.0), "Spacing X / Radial ring radius / Scatter volume X", group: "Clone", step: 0.05),
            ParamSpec("spacing_y", .number(0.0...100.0), "Spacing Y / Scatter volume Y", group: "Clone", step: 0.05),
            ParamSpec("spacing_z", .number(0.0...100.0), "Spacing Z / Scatter volume Z", group: "Clone", step: 0.05),
            ParamSpec("scale_x", .number(0.01...100.0), "Base instance X scale (0.01 to 100)", group: "Clone", step: 0.01),
            ParamSpec("scale_y", .number(0.01...100.0), "Base instance Y scale (0.01 to 100)", group: "Clone", step: 0.01),
            ParamSpec("scale_z", .number(0.01...100.0), "Base instance Z scale (0.01 to 100)", group: "Clone", step: 0.01),
            ParamSpec("align_to_normal", .bool, "Orient each instance along target surface normal (On Target / Surface / Poisson) or outward (Radial)", group: "Clone"),
            ParamSpec("poisson_min_distance", .number(0.005...10.0), "Minimum blue-noise spacing between points in Poisson Surface mode", group: "Clone", step: 0.01),
            ParamSpec("pos_map_strength", .number(0.0...50.0), "Position offset scale when position_map texture is wired", group: "Clone", step: 0.05),

            // Falloff
            ParamSpec("falloff_shape", .choice(FalloffShape.allCases.map(\.rawValue)),
                      "Falloff field shape driving per-copy modifiers: Sphere, Box, Plane, Noise, or None", group: "Falloff"),
            ParamSpec("falloff_center_x", .number(-50.0...50.0), "Falloff field center X", group: "Falloff", step: 0.05, unbounded: true),
            ParamSpec("falloff_center_y", .number(-50.0...50.0), "Falloff field center Y", group: "Falloff", step: 0.05, unbounded: true),
            ParamSpec("falloff_center_z", .number(-50.0...50.0), "Falloff field center Z", group: "Falloff", step: 0.05, unbounded: true),
            ParamSpec("falloff_radius", .number(0.01...100.0), "Falloff radius / box half-extent / plane span / noise wavelength", group: "Falloff", step: 0.05),
            ParamSpec("falloff_softness", .number(0.0...1.0), "Falloff edge softness (0 = crisp edge, 1 = smooth gradient)", group: "Falloff", step: 0.01),
            ParamSpec("falloff_invert", .bool, "Invert falloff weight (1 - weight)", group: "Falloff"),
        ]
        if falloffShape == .noise {
            specs.append(
                ParamSpec("falloff_noise_scale", .number(0.05...20.0), "3D noise frequency for Noise falloff", group: "Falloff", step: 0.05)
            )
        }
        specs += [
            // Falloff Modifiers (each multiplied by per-copy falloff weight)
            ParamSpec("falloff_offset_x", .number(-50.0...50.0), "X position offset multiplied by falloff weight", group: "Falloff Modifiers", step: 0.05, unbounded: true),
            ParamSpec("falloff_offset_y", .number(-50.0...50.0), "Y position offset multiplied by falloff weight", group: "Falloff Modifiers", step: 0.05, unbounded: true),
            ParamSpec("falloff_offset_z", .number(-50.0...50.0), "Z position offset multiplied by falloff weight", group: "Falloff Modifiers", step: 0.05, unbounded: true),
            ParamSpec("falloff_rot_x", .number(-360.0...360.0), "X Euler rotation (degrees) multiplied by falloff weight", group: "Falloff Modifiers", step: 0.5, unbounded: true),
            ParamSpec("falloff_rot_y", .number(-360.0...360.0), "Y Euler rotation (degrees) multiplied by falloff weight", group: "Falloff Modifiers", step: 0.5, unbounded: true),
            ParamSpec("falloff_rot_z", .number(-360.0...360.0), "Z Euler rotation (degrees) multiplied by falloff weight", group: "Falloff Modifiers", step: 0.5, unbounded: true),
            ParamSpec("falloff_scale", .number(-1.0...10.0), "Uniform scale delta multiplied by falloff weight (-1 shrinks to 0, +1 doubles)", group: "Falloff Modifiers", step: 0.01),
            ParamSpec("falloff_scale_x", .number(-1.0...10.0), "X scale delta multiplied by falloff weight", group: "Falloff Modifiers", step: 0.01),
            ParamSpec("falloff_scale_y", .number(-1.0...10.0), "Y scale delta multiplied by falloff weight", group: "Falloff Modifiers", step: 0.01),
            ParamSpec("falloff_scale_z", .number(-1.0...10.0), "Z scale delta multiplied by falloff weight", group: "Falloff Modifiers", step: 0.01),
            ParamSpec("falloff_color", .color, "Target tint color applied where falloff weight is active", group: "Falloff Modifiers"),
            ParamSpec("falloff_color_amount", .number(0.0...1.0), "Color blend strength multiplied by falloff weight", group: "Falloff Modifiers", step: 0.01),

            // Jitter & Seed
            ParamSpec("pos_jitter_x", .number(0.0...50.0), "Random X position offset per instance", group: "Jitter", step: 0.01),
            ParamSpec("pos_jitter_y", .number(0.0...50.0), "Random Y position offset per instance", group: "Jitter", step: 0.01),
            ParamSpec("pos_jitter_z", .number(0.0...50.0), "Random Z position offset per instance", group: "Jitter", step: 0.01),
            ParamSpec("rot_jitter_x", .number(-360.0...360.0), "Random X Euler rotation range in degrees", group: "Jitter", step: 0.5),
            ParamSpec("rot_jitter_y", .number(-360.0...360.0), "Random Y Euler rotation range in degrees", group: "Jitter", step: 0.5),
            ParamSpec("rot_jitter_z", .number(-360.0...360.0), "Random Z Euler rotation range in degrees", group: "Jitter", step: 0.5),
            ParamSpec("scale_jitter", .number(0.0...2.0), "Uniform random scale variation per instance", group: "Jitter", step: 0.01),
            ParamSpec("seed", .number(0...999999), "Deterministic seed for jitter and Scatter layouts", group: "Jitter", step: 1),

            // Transform (stage placement)
            ParamSpec("pos_x", .number(-20...20), "Cloner X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "Cloner Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "Cloner Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "Cloner X rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Cloner Y rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Cloner Z rotation", group: "Transform", step: 0.1, unbounded: true),

            // Material
            ParamSpec("base_color", .color, "Base albedo tint (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic factor", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive color (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("emissive_strength", .number(0...5), "Emissive intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "Studio IBL ambient reflection strength", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show this Clone node in Render 3D / 3D Stage", group: "Material"),
        ]
        return specs
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(mode.rawValue)
        case "count": .float(Double(totalCount))
        case "count_x": .float(Double(countX))
        case "count_y": .float(Double(countY))
        case "count_z": .float(Double(countZ))
        case "spacing_x": .float(spacingX)
        case "spacing_y": .float(spacingY)
        case "spacing_z": .float(spacingZ)
        case "scale_x": .float(baseScaleX)
        case "scale_y": .float(baseScaleY)
        case "scale_z": .float(baseScaleZ)
        case "align_to_normal": .bool(alignToNormal)
        case "poisson_min_distance": .float(poissonMinDistance)
        case "pos_jitter_x": .float(posJitterX)
        case "pos_jitter_y": .float(posJitterY)
        case "pos_jitter_z": .float(posJitterZ)
        case "rot_jitter_x": .float(rotJitterX)
        case "rot_jitter_y": .float(rotJitterY)
        case "rot_jitter_z": .float(rotJitterZ)
        case "scale_jitter": .float(scaleJitter)
        case "seed": .float(Double(seed))
        case "pos_map_strength": .float(Double(posMapStrength))
        // Falloff
        case "falloff_shape": .string(falloffShape.rawValue)
        case "falloff_center_x": .float(falloffCenterX)
        case "falloff_center_y": .float(falloffCenterY)
        case "falloff_center_z": .float(falloffCenterZ)
        case "falloff_radius": .float(falloffRadius)
        case "falloff_softness": .float(falloffSoftness)
        case "falloff_invert": .bool(falloffInvert)
        case "falloff_noise_scale": .float(falloffNoiseScale)
        // Falloff Modifiers
        case "falloff_offset_x": .float(falloffOffsetX)
        case "falloff_offset_y": .float(falloffOffsetY)
        case "falloff_offset_z": .float(falloffOffsetZ)
        case "falloff_rot_x": .float(falloffRotX)
        case "falloff_rot_y": .float(falloffRotY)
        case "falloff_rot_z": .float(falloffRotZ)
        case "falloff_scale": .float(falloffScaleUniform)
        case "falloff_scale_x": .float(falloffScaleX)
        case "falloff_scale_y": .float(falloffScaleY)
        case "falloff_scale_z": .float(falloffScaleZ)
        case "falloff_color": .string(falloffColorHex)
        case "falloff_color_amount": .float(falloffColorAmount)
        default: super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        var needsLayoutMeta = false
        var needsSampleRebuild = false

        switch (name, value) {
        case ("mode", .string(let s)):
            guard let m = CloneMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            if mode != m {
                mode = m
                needsLayoutMeta = true
                needsSampleRebuild = true
                needsResetPrevious = true
            }
        case ("count", .float(let v)):
            let next = Int(clampingRounded: v, to: 1...1_000_000)
            if totalCount != next {
                totalCount = next
                needsLayoutMeta = true
                needsSampleRebuild = (mode == .surfaceScatter || mode == .poissonSurface)
                needsResetPrevious = true
            }
        case ("count_x", .float(let v)):
            let next = Int(clampingRounded: v, to: 1...1000)
            if countX != next { countX = next; needsLayoutMeta = true; needsResetPrevious = true }
        case ("count_y", .float(let v)):
            let next = Int(clampingRounded: v, to: 1...1000)
            if countY != next { countY = next; needsLayoutMeta = true; needsResetPrevious = true }
        case ("count_z", .float(let v)):
            let next = Int(clampingRounded: v, to: 1...1000)
            if countZ != next { countZ = next; needsLayoutMeta = true; needsResetPrevious = true }
        case ("spacing_x", .float(let v)):
            spacingX = v.finiteOr(spacingX).clampedFinite(to: 0.0...100.0)
            needsSampleRebuild = (mode == .surfaceScatter || mode == .poissonSurface) && targetGeo == nil
            needsLayoutMeta = true
        case ("spacing_y", .float(let v)):
            spacingY = v.finiteOr(spacingY).clampedFinite(to: 0.0...100.0)
            needsLayoutMeta = true
        case ("spacing_z", .float(let v)):
            spacingZ = v.finiteOr(spacingZ).clampedFinite(to: 0.0...100.0)
            needsLayoutMeta = true
        case ("scale_x", .float(let v)):
            baseScaleX = v.finiteOr(baseScaleX).clampedFinite(to: 0.01...100.0)
            needsLayoutMeta = true
        case ("scale_y", .float(let v)):
            baseScaleY = v.finiteOr(baseScaleY).clampedFinite(to: 0.01...100.0)
            needsLayoutMeta = true
        case ("scale_z", .float(let v)):
            baseScaleZ = v.finiteOr(baseScaleZ).clampedFinite(to: 0.01...100.0)
            needsLayoutMeta = true
        case ("align_to_normal", .bool(let b)):
            alignToNormal = b
        case ("poisson_min_distance", .float(let v)):
            let next = v.finiteOr(poissonMinDistance).clampedFinite(to: 0.005...10.0)
            if abs(poissonMinDistance - next) > 1e-7 {
                poissonMinDistance = next
                needsLayoutMeta = true
                needsSampleRebuild = (mode == .poissonSurface)
            }
        case ("pos_jitter_x", .float(let v)):
            posJitterX = v.finiteOr(posJitterX).clampedFinite(to: 0.0...50.0)
        case ("pos_jitter_y", .float(let v)):
            posJitterY = v.finiteOr(posJitterY).clampedFinite(to: 0.0...50.0)
        case ("pos_jitter_z", .float(let v)):
            posJitterZ = v.finiteOr(posJitterZ).clampedFinite(to: 0.0...50.0)
        case ("rot_jitter_x", .float(let v)):
            rotJitterX = v.finiteOr(rotJitterX).clampedFinite(to: -360.0...360.0)
        case ("rot_jitter_y", .float(let v)):
            rotJitterY = v.finiteOr(rotJitterY).clampedFinite(to: -360.0...360.0)
        case ("rot_jitter_z", .float(let v)):
            rotJitterZ = v.finiteOr(rotJitterZ).clampedFinite(to: -360.0...360.0)
        case ("scale_jitter", .float(let v)):
            scaleJitter = v.finiteOr(scaleJitter).clampedFinite(to: 0.0...2.0)
        case ("seed", .float(let v)):
            let next = Int(clampingRounded: v, to: 0...999999)
            if seed != next {
                seed = next
                needsSampleRebuild = (mode == .surfaceScatter || mode == .poissonSurface)
                needsLayoutMeta = needsSampleRebuild
            }
        case ("pos_map_strength", .float(let v)):
            posMapStrength = Float(v.finiteOr(Double(posMapStrength)).clampedFinite(to: 0.0...50.0))

        // Falloff params (O(1) uniform update — zero CPU instance rebuild!)
        case ("falloff_shape", .string(let s)):
            guard let f = FalloffShape.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            falloffShape = f
        case ("falloff_center_x", .float(let v)):
            falloffCenterX = v.finiteOr(falloffCenterX).clampedFinite(to: -10_000.0...10_000.0)
        case ("falloff_center_y", .float(let v)):
            falloffCenterY = v.finiteOr(falloffCenterY).clampedFinite(to: -10_000.0...10_000.0)
        case ("falloff_center_z", .float(let v)):
            falloffCenterZ = v.finiteOr(falloffCenterZ).clampedFinite(to: -10_000.0...10_000.0)
        case ("falloff_radius", .float(let v)):
            falloffRadius = v.finiteOr(falloffRadius).clampedFinite(to: 0.01...1000.0)
        case ("falloff_softness", .float(let v)):
            falloffSoftness = v.finiteOr(falloffSoftness).clampedFinite(to: 0.0...1.0)
        case ("falloff_invert", .bool(let b)):
            falloffInvert = b
        case ("falloff_noise_scale", .float(let v)):
            falloffNoiseScale = v.finiteOr(falloffNoiseScale).clampedFinite(to: 0.05...20.0)

        // Falloff Modifiers (O(1) uniform update — zero CPU instance rebuild!)
        case ("falloff_offset_x", .float(let v)):
            falloffOffsetX = v.finiteOr(falloffOffsetX).clampedFinite(to: -1000.0...1000.0)
        case ("falloff_offset_y", .float(let v)):
            falloffOffsetY = v.finiteOr(falloffOffsetY).clampedFinite(to: -1000.0...1000.0)
        case ("falloff_offset_z", .float(let v)):
            falloffOffsetZ = v.finiteOr(falloffOffsetZ).clampedFinite(to: -1000.0...1000.0)
        case ("falloff_rot_x", .float(let v)):
            falloffRotX = v.finiteOr(falloffRotX).clampedFinite(to: -3600.0...3600.0)
        case ("falloff_rot_y", .float(let v)):
            falloffRotY = v.finiteOr(falloffRotY).clampedFinite(to: -3600.0...3600.0)
        case ("falloff_rot_z", .float(let v)):
            falloffRotZ = v.finiteOr(falloffRotZ).clampedFinite(to: -3600.0...3600.0)
        case ("falloff_scale", .float(let v)):
            falloffScaleUniform = v.finiteOr(falloffScaleUniform).clampedFinite(to: -1.0...10.0)
        case ("falloff_scale_x", .float(let v)):
            falloffScaleX = v.finiteOr(falloffScaleX).clampedFinite(to: -1.0...10.0)
        case ("falloff_scale_y", .float(let v)):
            falloffScaleY = v.finiteOr(falloffScaleY).clampedFinite(to: -1.0...10.0)
        case ("falloff_scale_z", .float(let v)):
            falloffScaleZ = v.finiteOr(falloffScaleZ).clampedFinite(to: -1.0...10.0)
        case ("falloff_color", .string(let s)):
            falloffColorHex = s
        case ("falloff_color_amount", .float(let v)):
            falloffColorAmount = v.finiteOr(falloffColorAmount).clampedFinite(to: 0.0...1.0)

        default:
            super.setParam(name, value)
            if name == "pos_x" || name == "pos_y" || name == "pos_z"
                || name == "rot_x" || name == "rot_y" || name == "rot_z"
                || name == "scale" {
                computeDirty = true
            }
            return
        }

        if needsLayoutMeta || needsSampleRebuild {
            refreshLayoutMetadata(rebuildSourceSamples: needsSampleRebuild)
        } else {
            computeDirty = true
            markDirty()
        }
    }

    // MARK: - GPU Buffer Management & Target Sample Upload (Zero Per-Copy CPU Loop for Procedural Modes)

    private func computeRequestedCount() -> Int {
        let srcTris = max(1, scene.triangleCount)
        let maxCap = max(1, min(1_000_000, 20_000_000 / srcTris))
        switch mode {
        case .grid:
            let gx = Int64(max(1, countX))
            let gy = Int64(max(1, countY))
            let gz = Int64(max(1, countZ))
            let prod = min(Int64(maxCap), gx * gy * gz)
            return Int(max(1, prod))
        case .line, .radial, .scatter, .onTarget, .surfaceScatter, .poissonSurface:
            return min(max(1, totalCount), maxCap)
        }
    }

    private func refreshLayoutMetadata(rebuildSourceSamples: Bool) {
        let requested = computeRequestedCount()
        if rebuildSourceSamples {
            sourceSamplesDirty = true
        }

        switch mode {
        case .onTarget:
            if sourceSamplesDirty {
                uploadOnTargetVertices()
                sourceSamplesDirty = false
            }
            activeInstanceCount = requested
        case .surfaceScatter, .poissonSurface:
            if sourceSamplesDirty {
                uploadSurfaceSamples(count: requested)
                sourceSamplesDirty = false
            }
            activeInstanceCount = max(1, sourceSampleCount)
        case .grid, .line, .radial, .scatter:
            activeInstanceCount = requested
        }

        ensureGPUBuffers()
        let bounds = analyticalBounds()
        bindGPUInstanceBuffer(pickInstanceBuffer, count: min(activeInstanceCount, Self.maxPickInstances), bounds: bounds)
        computeDirty = true
        markDirty()
    }

    private func uploadOnTargetVertices() {
        let verts = targetGeo?.vertices ?? []
        guard !verts.isEmpty else {
            sourceSampleBuffer = nil
            sourceSampleCount = 0
            sourceSampleBounds = nil
            return
        }
        var samples: [GPUCloneSourceSample] = []
        samples.reserveCapacity(verts.count)
        var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for tv in verts {
            let p = SIMD3<Float>(tv.position.x, tv.position.y, tv.position.z)
            let n = SIMD3<Float>(tv.normal.x, tv.normal.y, tv.normal.z)
            samples.append(GPUCloneSourceSample(
                posAndU: SIMD4(p.x, p.y, p.z, tv.uv.x),
                normalAndV: SIMD4(n.x, n.y, n.z, tv.uv.y)
            ))
            bMin = simd_min(bMin, p)
            bMax = simd_max(bMax, p)
        }
        let byteLen = MemoryLayout<GPUCloneSourceSample>.stride * samples.count
        sourceSampleBuffer = samples.withUnsafeBytes { raw in
            context.device.makeBuffer(bytes: raw.baseAddress!, length: byteLen, options: .storageModeShared)
        }
        sourceSampleCount = samples.count
        sourceSampleBounds = (bMin, bMax)
    }

    private func uploadSurfaceSamples(count: Int) {
        let pts = Self.distributePointsOnFaces(
            target: targetGeo,
            count: count,
            poissonMinDistance: mode == .poissonSurface ? Float(poissonMinDistance) : 0,
            fallbackRadius: max(Float(spacingX), 0.75),
            seed: UInt64(max(0, seed))
        )
        guard !pts.isEmpty else {
            sourceSampleBuffer = nil
            sourceSampleCount = 0
            sourceSampleBounds = nil
            return
        }
        var samples: [GPUCloneSourceSample] = []
        samples.reserveCapacity(pts.count)
        var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for s in pts {
            samples.append(GPUCloneSourceSample(
                posAndU: SIMD4(s.pos.x, s.pos.y, s.pos.z, s.uv.x),
                normalAndV: SIMD4(s.normal.x, s.normal.y, s.normal.z, s.uv.y)
            ))
            bMin = simd_min(bMin, s.pos)
            bMax = simd_max(bMax, s.pos)
        }
        let byteLen = MemoryLayout<GPUCloneSourceSample>.stride * samples.count
        sourceSampleBuffer = samples.withUnsafeBytes { raw in
            context.device.makeBuffer(bytes: raw.baseAddress!, length: byteLen, options: .storageModeShared)
        }
        sourceSampleCount = samples.count
        sourceSampleBounds = (bMin, bMax)
    }

    internal func ensureGPUBuffers() {
        let needed = max(1, activeInstanceCount)
        if satinInstanceUniformsBuffer == nil || satinInstanceColorBuffer == nil || allocatedInstanceCapacity < needed {
            let cap = max(needed, min(1_000_000, max(128, allocatedInstanceCapacity * 2)))
            let uBytes = MemoryLayout<InstanceMatrixUniforms>.stride * cap
            let cBytes = MemoryLayout<SIMD4<Float>>.stride * cap
            satinInstanceUniformsBuffer = context.device.makeBuffer(length: uBytes, options: .storageModeShared)
            satinInstanceUniformsBuffer?.label = "CloneNode.InstanceMatrixUniforms"
            satinInstanceColorBuffer = context.device.makeBuffer(length: cBytes, options: .storageModeShared)
            satinInstanceColorBuffer?.label = "CloneNode.InstanceColors"
            // Initialize to identity/white so any premature draw before first compute is well-defined
            if let cBuf = satinInstanceColorBuffer {
                let ptr = cBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: cap)
                ptr.initialize(repeating: SIMD4<Float>(1, 1, 1, 1), count: cap)
            }
            if let uBuf = satinInstanceUniformsBuffer {
                let ptr = uBuf.contents().bindMemory(to: InstanceMatrixUniforms.self, capacity: cap)
                ptr.initialize(repeating: InstanceMatrixUniforms(), count: cap)
            }
            allocatedInstanceCapacity = cap
            gpuBufferGeneration &+= 1
            needsResetPrevious = true
        }

        let pickNeeded = min(needed, Self.maxPickInstances)
        if pickInstanceBuffer == nil || allocatedPickCapacity < pickNeeded {
            let pickCap = max(pickNeeded, min(Self.maxPickInstances, max(128, allocatedPickCapacity * 2)))
            pickInstanceBuffer = context.device.makeBuffer(
                length: MemoryLayout<GPUInstanceData>.stride * pickCap,
                options: .storageModeShared
            )
            pickInstanceBuffer?.label = "CloneNode.PickInstances"
            allocatedPickCapacity = pickCap
        }
    }

    private func analyticalBounds() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let baseScale = SIMD3<Float>(Float(baseScaleX), Float(baseScaleY), Float(baseScaleZ))
        let halfExt = (scene.maxBounds - scene.minBounds) * 0.5 * baseScale
        let sp = SIMD3<Float>(Float(spacingX), Float(spacingY), Float(spacingZ))
        let pj = SIMD3<Float>(Float(posJitterX), Float(posJitterY), Float(posJitterZ))
        var bMin: SIMD3<Float>
        var bMax: SIMD3<Float>

        switch mode {
        case .grid:
            let half = SIMD3<Float>(
                Float(max(0, countX - 1)) * 0.5 * sp.x,
                Float(max(0, countY - 1)) * 0.5 * sp.y,
                Float(max(0, countZ - 1)) * 0.5 * sp.z
            )
            bMin = -half
            bMax = half
        case .line:
            let hx = Float(max(0, activeInstanceCount - 1)) * 0.5 * sp.x
            bMin = SIMD3(-hx, 0, 0)
            bMax = SIMD3(hx, 0, 0)
        case .radial:
            let r = max(sp.x, 0.001)
            bMin = SIMD3(-r, 0, -r)
            bMax = SIMD3(r, 0, r)
        case .scatter:
            let half = sp * 0.5
            bMin = -half
            bMax = half
        case .onTarget, .surfaceScatter, .poissonSurface:
            if let sb = sourceSampleBounds {
                bMin = sb.min
                bMax = sb.max
            } else {
                let r = max(sp.x, 0.75)
                bMin = SIMD3(-r, -r, -r)
                bMax = SIMD3(r, r, r)
            }
        }
        return (bMin - halfExt - pj, bMax + halfExt + pj)
    }

    // MARK: - GPU Compute Dispatch

    /// Evaluates all `activeInstanceCount` copies + falloff weights + modifiers directly on the GPU,
    /// writing into `satinInstanceUniformsBuffer`, `satinInstanceColorBuffer`, and `pickInstanceBuffer`.
    public func encodeCompute(on commandBuffer: MTLCommandBuffer, parentModelMatrix: simd_float4x4) {
        ensureGPUBuffers()
        let count = max(1, activeInstanceCount)
        guard let uniformsBuf = satinInstanceUniformsBuffer,
              let colorsBuf = satinInstanceColorBuffer,
              let pickBuf = pickInstanceBuffer else { return }

        let wired = currentWiredTextures
        let posTex = wired["position_map"]
        let scaleTex = wired["scale_map"]
        let hasLiveMaps = (posTex != nil || scaleTex != nil)
        let matrixChanged = (lastParentModelMatrix != parentModelMatrix)
        guard computeDirty || matrixChanged || hasLiveMaps || needsResetPrevious else { return }

        let falloffRGB = RGBColor(hex: falloffColorHex) ?? RGBColor(r: 1.0, g: 0.42, b: 0.21, a: 1.0)
        let falloffLin = RenderContext.srgbToLinear3(SIMD3(Float(falloffRGB.r), Float(falloffRGB.g), Float(falloffRGB.b)))

        let pickCount = UInt32(min(count, allocatedPickCapacity))
        var u = GPUCloneUniforms(
            parentModelMatrix: parentModelMatrix,
            countsAndMode: SIMD4<UInt32>(
                UInt32(count),
                mode.rawKind,
                UInt32(max(1, countX)),
                UInt32(max(1, countY))
            ),
            gridZAndFlags: SIMD4<UInt32>(
                UInt32(max(1, countZ)),
                UInt32(max(0, seed)),
                alignToNormal ? 1 : 0,
                UInt32(sourceSampleCount)
            ),
            mapAndResetFlags: SIMD4<UInt32>(
                posTex != nil ? 1 : 0,
                scaleTex != nil ? 1 : 0,
                needsResetPrevious ? 1 : 0,
                pickCount
            ),
            spacingAndPosMap: SIMD4<Float>(Float(spacingX), Float(spacingY), Float(spacingZ), posMapStrength),
            baseScaleAndJitter: SIMD4<Float>(Float(baseScaleX), Float(baseScaleY), Float(baseScaleZ), Float(scaleJitter)),
            posJitter: SIMD4<Float>(Float(posJitterX), Float(posJitterY), Float(posJitterZ), 0),
            rotJitter: SIMD4<Float>(Float(rotJitterX), Float(rotJitterY), Float(rotJitterZ), 0),
            falloffParams: SIMD4<Float>(
                Float(falloffShape.rawKind),
                Float(max(0.001, falloffRadius)),
                Float(min(max(falloffSoftness, 0.0), 1.0)),
                falloffInvert ? 1.0 : 0.0
            ),
            falloffCenterAndNoise: SIMD4<Float>(
                Float(falloffCenterX),
                Float(falloffCenterY),
                Float(falloffCenterZ),
                Float(falloffNoiseScale)
            ),
            falloffOffset: SIMD4<Float>(Float(falloffOffsetX), Float(falloffOffsetY), Float(falloffOffsetZ), 0),
            falloffRot: SIMD4<Float>(Float(falloffRotX), Float(falloffRotY), Float(falloffRotZ), 0),
            falloffScale: SIMD4<Float>(Float(falloffScaleX), Float(falloffScaleY), Float(falloffScaleZ), Float(falloffScaleUniform)),
            falloffColorAndAmount: SIMD4<Float>(falloffLin.x, falloffLin.y, falloffLin.z, Float(falloffColorAmount))
        )

        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.label = "CloneNode.Compute"
        enc.setComputePipelineState(computePipeline)
        enc.setBytes(&u, length: MemoryLayout<GPUCloneUniforms>.stride, index: 0)
        enc.setBuffer(uniformsBuf, offset: 0, index: 1)
        enc.setBuffer(colorsBuf, offset: 0, index: 2)
        enc.setBuffer(pickBuf, offset: 0, index: 3)
        // Always bind a valid buffer at slot 4 (falls back to pickBuf when unused so Metal validation is happy)
        enc.setBuffer(sourceSampleBuffer ?? pickBuf, offset: 0, index: 4)
        enc.setTexture(posTex ?? fallbackTexture, index: 0)
        enc.setTexture(scaleTex ?? fallbackTexture, index: 1)

        let w = min(max(1, computePipeline.maxTotalThreadsPerThreadgroup), 256)
        let groups = (count + w - 1) / w
        enc.dispatchThreadgroups(
            MTLSize(width: groups, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1)
        )
        enc.endEncoding()

        computeDirty = false
        needsResetPrevious = false
        lastParentModelMatrix = parentModelMatrix
    }

    /// Reads back the GPU-computed world transform and linear RGBA tint for copy `index`
    /// (intended for diagnostics and tests after the command buffer completes).
    public func readComputedInstance(at index: Int) -> (modelMatrix: simd_float4x4, color: SIMD4<Float>)? {
        guard index >= 0, index < activeInstanceCount,
              let uBuf = satinInstanceUniformsBuffer,
              let cBuf = satinInstanceColorBuffer else { return nil }
        let u = uBuf.contents().bindMemory(to: InstanceMatrixUniforms.self, capacity: activeInstanceCount)[index]
        let c = cBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: activeInstanceCount)[index]
        return (u.modelMatrix, c)
    }

    // MARK: - Metal Compute Pipeline & Shader Source

    private static func pipeline(for device: MTLDevice) throws -> MTLComputePipelineState {
        let key = ObjectIdentifier(device)
        if let existing = cachedPipelines[key] { return existing }
        let library = try device.makeLibrary(source: cloneComputeMSL, options: nil)
        guard let fn = library.makeFunction(name: "cloneEvaluateKernel") else {
            throw RenderError(description: "missing cloneEvaluateKernel compute function")
        }
        let state = try device.makeComputePipelineState(function: fn)
        cachedPipelines[key] = state
        return state
    }

    private static func fallbackMapTexture(for device: MTLDevice) throws -> MTLTexture {
        let key = ObjectIdentifier(device)
        if let existing = cachedFallbackTextures[key] { return existing }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw RenderError(description: "failed to create CloneNode fallback texture")
        }
        var px: [UInt8] = [128, 128, 128, 255]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        cachedFallbackTextures[key] = tex
        return tex
    }

    private static let cloneComputeMSL: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct SatinInstanceMatrixUniforms {
        float4x4 modelMatrix;
        float3x3 normalMatrix;
        float4x4 previousModelMatrix;
    };

    struct GPUClonePickInstance {
        float4x4 transform;
        float4 tintAndScale;
        float4 mapUV;
    };

    struct GPUCloneSourceSample {
        float4 posAndU;
        float4 normalAndV;
    };

    struct GPUCloneUniforms {
        float4x4 parentModelMatrix;
        uint4 countsAndMode;        // (activeCount, modeRaw, countX, countY)
        uint4 gridZAndFlags;        // (countZ, seed, alignToNormal, sourceSampleCount)
        uint4 mapAndResetFlags;     // (hasPositionMap, hasScaleMap, resetPrevious, pickBufferCount)
        float4 spacingAndPosMap;    // (spacingX, spacingY, spacingZ, posMapStrength)
        float4 baseScaleAndJitter;  // (baseScaleX, baseScaleY, baseScaleZ, scaleJitter)
        float4 posJitter;           // (posJitterX, posJitterY, posJitterZ, 0)
        float4 rotJitter;           // (rotJitterX, rotJitterY, rotJitterZ, 0)
        float4 falloffParams;       // (shapeRaw, radius, softness, invert)
        float4 falloffCenterAndNoise; // (centerX, centerY, centerZ, noiseScale)
        float4 falloffOffset;       // (offsetX, offsetY, offsetZ, 0)
        float4 falloffRot;          // (rotX, rotY, rotZ, 0)
        float4 falloffScale;        // (scaleX, scaleY, scaleZ, uniformScale)
        float4 falloffColorAndAmount; // (linearR, linearG, linearB, colorAmount)
    };

    inline ulong cloneHashU64(ulong seed, ulong index, ulong channel) {
        ulong z = seed * 0x9E3779B97F4A7C15ul;
        z ^= (index + 1ul) * 0xBF58476D1CE4E5B9ul;
        z ^= (channel + 1ul) * 0x94D049BB133111EBul;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ul;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBul;
        return z ^ (z >> 31);
    }

    inline float cloneHashUnit(ulong seed, ulong index, ulong channel) {
        return float(cloneHashU64(seed, index, channel) >> 40) / float(1u << 24);
    }

    inline float3x3 cloneEuler3x3(float3 deg) {
        float3 rad = deg * (3.14159265358979323846f / 180.0f);
        float cx = cos(rad.x), sx = sin(rad.x);
        float cy = cos(rad.y), sy = sin(rad.y);
        float cz = cos(rad.z), sz = sin(rad.z);
        float3x3 mx = float3x3(
            float3(1.0f, 0.0f, 0.0f),
            float3(0.0f, cx, sx),
            float3(0.0f, -sx, cx)
        );
        float3x3 my = float3x3(
            float3(cy, 0.0f, -sy),
            float3(0.0f, 1.0f, 0.0f),
            float3(sy, 0.0f, cy)
        );
        float3x3 mz = float3x3(
            float3(cz, sz, 0.0f),
            float3(-sz, cz, 0.0f),
            float3(0.0f, 0.0f, 1.0f)
        );
        return mz * my * mx;
    }

    inline float3x3 cloneAlignUp3x3(float3 normal) {
        float len = length(normal);
        if (len <= 1e-5f) return float3x3(1.0f);
        float3 up = normal / len;
        float3 ref = abs(up.y) < 0.99f ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
        float3 right = normalize(cross(ref, up));
        float3 fwd = cross(up, right);
        return float3x3(right, up, fwd);
    }

    // Smooth 3D value noise + 3-octave fBm for Noise falloff
    inline float hash31(float3 p) {
        float3 q = fract(p * 0.1031f);
        q += dot(q, q.yzx + 33.33f);
        return fract((q.x + q.y) * q.z);
    }

    inline float valueNoise3D(float3 p) {
        float3 i = floor(p);
        float3 f = fract(p);
        float3 u = f * f * (3.0f - 2.0f * f);
        float n000 = hash31(i + float3(0, 0, 0));
        float n100 = hash31(i + float3(1, 0, 0));
        float n010 = hash31(i + float3(0, 1, 0));
        float n110 = hash31(i + float3(1, 1, 0));
        float n001 = hash31(i + float3(0, 0, 1));
        float n101 = hash31(i + float3(1, 0, 1));
        float n011 = hash31(i + float3(0, 1, 1));
        float n111 = hash31(i + float3(1, 1, 1));
        float nx00 = mix(n000, n100, u.x);
        float nx10 = mix(n010, n110, u.x);
        float nx01 = mix(n001, n101, u.x);
        float nx11 = mix(n011, n111, u.x);
        float nxy0 = mix(nx00, nx10, u.y);
        float nxy1 = mix(nx01, nx11, u.y);
        return mix(nxy0, nxy1, u.z);
    }

    inline float fbm3D(float3 p) {
        float sum = 0.0f;
        float amp = 0.55f;
        float norm = 0.0f;
        for (int o = 0; o < 3; ++o) {
            sum += amp * valueNoise3D(p);
            norm += amp;
            p = p * 2.03f + float3(17.1f, 31.7f, 11.3f);
            amp *= 0.5f;
        }
        return sum / max(norm, 1e-5f);
    }

    inline float evaluateFalloff(float3 pos, constant GPUCloneUniforms &u) {
        uint shape = uint(u.falloffParams.x + 0.5f);
        float radius = max(u.falloffParams.y, 1e-4f);
        float softness = clamp(u.falloffParams.z, 0.0f, 1.0f);
        bool invert = u.falloffParams.w > 0.5f;
        float3 center = u.falloffCenterAndNoise.xyz;
        float noiseScale = max(u.falloffCenterAndNoise.w, 0.05f);

        float w = 0.0f;
        if (shape == 1u) {
            // Sphere
            float d = length(pos - center) / radius;
            if (softness < 1e-4f) {
                w = (d <= 1.0f) ? 1.0f : 0.0f;
            } else {
                w = 1.0f - smoothstep(1.0f - softness, 1.0f, d);
            }
        } else if (shape == 2u) {
            // Box (axis-aligned cube of half-extent = radius)
            float3 q = abs(pos - center) / radius;
            float d = max(q.x, max(q.y, q.z));
            if (softness < 1e-4f) {
                w = (d <= 1.0f) ? 1.0f : 0.0f;
            } else {
                w = 1.0f - smoothstep(1.0f - softness, 1.0f, d);
            }
        } else if (shape == 3u) {
            // Plane (sweeping along X across center.x with span = radius)
            float signedD = (pos.x - center.x) / radius;
            if (softness < 1e-4f) {
                w = (signedD <= 0.0f) ? 1.0f : 0.0f;
            } else {
                float halfSoft = max(softness * 0.5f, 1e-4f);
                w = 1.0f - smoothstep(-halfSoft, halfSoft, signedD);
            }
        } else if (shape == 4u) {
            // 3D Noise
            float freq = noiseScale / max(0.25f, radius * 0.25f);
            float raw = fbm3D((pos - center) * freq);
            if (softness < 1e-4f) {
                w = (raw >= 0.5f) ? 1.0f : 0.0f;
            } else {
                float edge0 = 0.5f * (1.0f - softness);
                float edge1 = 1.0f - edge0;
                w = smoothstep(edge0, edge1, raw);
            }
        }

        return invert ? (1.0f - w) : w;
    }

    inline float3x3 safeNormalMatrix(float4x4 m) {
        float3 c0 = m[0].xyz;
        float3 c1 = m[1].xyz;
        float3 c2 = m[2].xyz;
        float3 r0 = cross(c1, c2);
        float3 r1 = cross(c2, c0);
        float3 r2 = cross(c0, c1);
        float det = dot(c0, r0);
        if (abs(det) > 1e-8f) {
            float invDet = 1.0f / det;
            return float3x3(r0 * invDet, r1 * invDet, r2 * invDet);
        }
        return float3x3(1.0f);
    }

    kernel void cloneEvaluateKernel(
        uint gid [[thread_position_in_grid]],
        constant GPUCloneUniforms &u [[buffer(0)]],
        device SatinInstanceMatrixUniforms *outUniforms [[buffer(1)]],
        device float4 *outColors [[buffer(2)]],
        device GPUClonePickInstance *outPick [[buffer(3)]],
        const device GPUCloneSourceSample *sourceSamples [[buffer(4)]],
        texture2d<float, access::sample> positionMap [[texture(0)]],
        texture2d<float, access::sample> scaleMap [[texture(1)]]
    ) {
        uint count = u.countsAndMode.x;
        if (gid >= count) return;

        uint mode = u.countsAndMode.y;
        uint countX = max(1u, u.countsAndMode.z);
        uint countY = max(1u, u.countsAndMode.w);
        uint countZ = max(1u, u.gridZAndFlags.x);
        ulong seed = ulong(u.gridZAndFlags.y);
        bool alignToNormal = u.gridZAndFlags.z != 0u;
        uint sampleCount = u.gridZAndFlags.w;

        float3 sp = u.spacingAndPosMap.xyz;
        float posMapStr = u.spacingAndPosMap.w;
        float3 baseScale = u.baseScaleAndJitter.xyz;
        float scaleJit = u.baseScaleAndJitter.w;

        float3 pos = float3(0.0f);
        float3x3 rotMat = float3x3(1.0f);
        float2 uv = float2(count > 1u ? float(gid) / float(count - 1u) : 0.5f, 0.5f);

        if (mode == 0u) {
            // Grid
            uint ix = gid % countX;
            uint iy = (gid / countX) % countY;
            uint iz = gid / (countX * countY);
            pos = float3(
                (float(ix) - float(countX - 1u) * 0.5f) * sp.x,
                (float(iy) - float(countY - 1u) * 0.5f) * sp.y,
                (float(iz) - float(countZ - 1u) * 0.5f) * sp.z
            );
            uv = float2(
                countX > 1u ? float(ix) / float(countX - 1u) : 0.5f,
                countZ > 1u ? float(iz) / float(countZ - 1u) : (countY > 1u ? float(iy) / float(countY - 1u) : 0.5f)
            );
        } else if (mode == 1u) {
            // Line
            float centered = float(gid) - float(count - 1u) * 0.5f;
            pos = float3(centered * sp.x, 0.0f, 0.0f);
        } else if (mode == 2u) {
            // Radial
            float angle = (float(gid) / float(max(1u, count))) * 6.283185307179586f;
            float radius = max(sp.x, 0.001f);
            float3 dir = float3(cos(angle), 0.0f, sin(angle));
            pos = dir * radius;
            if (alignToNormal) {
                rotMat = cloneAlignUp3x3(dir);
            }
        } else if (mode == 3u) {
            // Scatter
            float rx = cloneHashUnit(seed, ulong(gid), 0ul) * 2.0f - 1.0f;
            float ry = cloneHashUnit(seed, ulong(gid), 1ul) * 2.0f - 1.0f;
            float rz = cloneHashUnit(seed, ulong(gid), 2ul) * 2.0f - 1.0f;
            pos = float3(rx * sp.x * 0.5f, ry * sp.y * 0.5f, rz * sp.z * 0.5f);
            uv = float2(rx * 0.5f + 0.5f, rz * 0.5f + 0.5f);
        } else if (mode == 4u) {
            // On Target
            if (sampleCount > 0u) {
                uint vIdx = uint(cloneHashU64(seed, ulong(gid), 11ul) % ulong(sampleCount));
                GPUCloneSourceSample s = sourceSamples[vIdx];
                pos = s.posAndU.xyz;
                uv = float2(s.posAndU.w, s.normalAndV.w);
                if (alignToNormal) {
                    rotMat = cloneAlignUp3x3(s.normalAndV.xyz);
                }
            } else {
                float y = 1.0f - (float(gid) / float(max(1u, count - 1u))) * 2.0f;
                float r = sqrt(max(0.0f, 1.0f - y * y));
                float theta = float(gid) * 2.39996323f;
                float3 dir = float3(cos(theta) * r, y, sin(theta) * r);
                pos = dir * max(sp.x, 0.5f);
                if (alignToNormal) {
                    rotMat = cloneAlignUp3x3(dir);
                }
            }
        } else {
            // Surface Scatter (5) & Poisson Surface (6)
            if (sampleCount > 0u) {
                GPUCloneSourceSample s = sourceSamples[gid % sampleCount];
                pos = s.posAndU.xyz;
                uv = float2(s.posAndU.w, s.normalAndV.w);
                if (alignToNormal) {
                    rotMat = cloneAlignUp3x3(s.normalAndV.xyz);
                }
            }
        }

        // Deterministic position jitter
        if (u.posJitter.x > 0.0f || u.posJitter.y > 0.0f || u.posJitter.z > 0.0f) {
            float jx = (cloneHashUnit(seed, ulong(gid), 3ul) * 2.0f - 1.0f) * u.posJitter.x;
            float jy = (cloneHashUnit(seed, ulong(gid), 4ul) * 2.0f - 1.0f) * u.posJitter.y;
            float jz = (cloneHashUnit(seed, ulong(gid), 5ul) * 2.0f - 1.0f) * u.posJitter.z;
            pos += float3(jx, jy, jz);
        }

        // Deterministic rotation jitter
        if (u.rotJitter.x != 0.0f || u.rotJitter.y != 0.0f || u.rotJitter.z != 0.0f) {
            float rx = (cloneHashUnit(seed, ulong(gid), 6ul) * 2.0f - 1.0f) * u.rotJitter.x;
            float ry = (cloneHashUnit(seed, ulong(gid), 7ul) * 2.0f - 1.0f) * u.rotJitter.y;
            float rz = (cloneHashUnit(seed, ulong(gid), 8ul) * 2.0f - 1.0f) * u.rotJitter.z;
            rotMat = rotMat * cloneEuler3x3(float3(rx, ry, rz));
        }

        // Deterministic scale jitter
        float uniJitter = 1.0f;
        if (scaleJit > 0.0f) {
            float j = (cloneHashUnit(seed, ulong(gid), 9ul) * 2.0f - 1.0f) * scaleJit;
            uniJitter = max(0.01f, 1.0f + j);
        }

        // Optional wired position_map & scale_map textures (sampled directly on GPU)
        constexpr sampler mapSampler(filter::linear, address::clamp_to_edge);
        if (u.mapAndResetFlags.x != 0u) {
            float4 pm = positionMap.sample(mapSampler, uv);
            pos += (pm.rgb * 2.0f - 1.0f) * posMapStr;
        }
        float mapScale = 1.0f;
        if (u.mapAndResetFlags.y != 0u) {
            float4 sm = scaleMap.sample(mapSampler, uv);
            float lum = dot(sm.rgb, float3(0.2126f, 0.7152f, 0.0722f));
            mapScale = max(0.01f, lum * 2.0f);
        }

        // Evaluate falloff weight [0, 1] at the copy's pre-modifier position
        float w = evaluateFalloff(pos, u);

        // Apply falloff-driven modifiers multiplied by falloff weight `w`
        pos += u.falloffOffset.xyz * w;
        if (w > 1e-6f && (u.falloffRot.x != 0.0f || u.falloffRot.y != 0.0f || u.falloffRot.z != 0.0f)) {
            rotMat = rotMat * cloneEuler3x3(u.falloffRot.xyz * w);
        }
        float3 falloffScaleMult = max(
            float3(0.001f),
            float3(1.0f) + (u.falloffScale.xyz + float3(u.falloffScale.w)) * w
        );
        float3 finalScale = max(float3(0.0005f), baseScale * uniJitter * mapScale * falloffScaleMult);

        float3 col0 = rotMat[0] * finalScale.x;
        float3 col1 = rotMat[1] * finalScale.y;
        float3 col2 = rotMat[2] * finalScale.z;
        float4x4 localXform = float4x4(
            float4(col0, 0.0f),
            float4(col1, 0.0f),
            float4(col2, 0.0f),
            float4(pos, 1.0f)
        );
        float4x4 worldModel = u.parentModelMatrix * localXform;

        float3 tintRGB = mix(float3(1.0f), u.falloffColorAndAmount.rgb, saturate(u.falloffColorAndAmount.w * w));

        float4x4 prevModel = (u.mapAndResetFlags.z != 0u) ? worldModel : outUniforms[gid].modelMatrix;
        outUniforms[gid].modelMatrix = worldModel;
        outUniforms[gid].normalMatrix = safeNormalMatrix(worldModel);
        outUniforms[gid].previousModelMatrix = prevModel;
        outColors[gid] = float4(tintRGB, 1.0f);

        if (gid < u.mapAndResetFlags.w) {
            outPick[gid].transform = localXform;
            outPick[gid].tintAndScale = float4(tintRGB, 1.0f);
            outPick[gid].mapUV = float4(uv, w, 0.0f);
        }
    }
    """

    // MARK: - Area-Weighted Face Distribution & 3D Spatial-Hash Poisson Disk Sampling

    private static func hashU64(seed: UInt64, index: UInt64, channel: UInt64) -> UInt64 {
        var z = seed &* 0x9E3779B97F4A7C15
        z ^= (index &+ 1) &* 0xBF58476D1CE4E5B9
        z ^= (channel &+ 1) &* 0x94D049BB133111EB
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    private static func hashUnit(seed: UInt64, index: UInt64, channel: UInt64) -> Float {
        Float(hashU64(seed: seed, index: index, channel: channel) >> 40) / Float(1 << 24)
    }

    private struct GridCellKey: Hashable {
        let x: Int32, y: Int32, z: Int32
    }

    /// Distributes points uniformly by triangle area across `target` faces, with optional
    /// 3D spatial-hash Poisson-disk minimum-distance rejection (blue-noise, zero clumping).
    /// Falls back to a sphere surface of `fallbackRadius` when no target mesh is connected.
    private static func distributePointsOnFaces(
        target: ModelSceneData?,
        count: Int,
        poissonMinDistance: Float,
        fallbackRadius: Float,
        seed: UInt64
    ) -> [(pos: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>)] {
        let targetCount = max(1, count)
        let usePoisson = poissonMinDistance > 1e-4
        let minDistSq = poissonMinDistance * poissonMinDistance
        let cellSize = max(1e-4, poissonMinDistance)
        let invCell = 1.0 / cellSize

        var cdf: [Float] = []
        var totalArea: Float = 0
        let verts = target?.vertices ?? []
        let idxs = target?.indices ?? []
        let triCount = idxs.count / 3
        if triCount > 0 && !verts.isEmpty {
            cdf.reserveCapacity(triCount)
            for t in 0..<triCount {
                let i0 = Int(idxs[t * 3]), i1 = Int(idxs[t * 3 + 1]), i2 = Int(idxs[t * 3 + 2])
                guard i0 < verts.count, i1 < verts.count, i2 < verts.count else {
                    cdf.append(totalArea)
                    continue
                }
                let p0 = SIMD3<Float>(verts[i0].position.x, verts[i0].position.y, verts[i0].position.z)
                let p1 = SIMD3<Float>(verts[i1].position.x, verts[i1].position.y, verts[i1].position.z)
                let p2 = SIMD3<Float>(verts[i2].position.x, verts[i2].position.y, verts[i2].position.z)
                let area = 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0))
                totalArea += max(0, area)
                cdf.append(totalArea)
            }
        }

        func sampleCandidate(attempt: UInt64) -> (pos: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>) {
            let r0 = hashUnit(seed: seed, index: attempt, channel: 21)
            let r1 = hashUnit(seed: seed, index: attempt, channel: 22)
            let r2 = hashUnit(seed: seed, index: attempt, channel: 23)
            if totalArea > 1e-7 && !cdf.isEmpty {
                let pick = r0 * totalArea
                var lo = 0
                var hi = cdf.count - 1
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if cdf[mid] < pick { lo = mid + 1 } else { hi = mid }
                }
                let i0 = Int(idxs[lo * 3]), i1 = Int(idxs[lo * 3 + 1]), i2 = Int(idxs[lo * 3 + 2])
                let v0 = verts[i0], v1 = verts[i1], v2 = verts[i2]
                let sq = sqrt(max(0, r1))
                let b0 = 1.0 - sq
                let b1 = sq * (1.0 - r2)
                let b2 = sq * r2
                let p0 = SIMD3<Float>(v0.position.x, v0.position.y, v0.position.z)
                let p1 = SIMD3<Float>(v1.position.x, v1.position.y, v1.position.z)
                let p2 = SIMD3<Float>(v2.position.x, v2.position.y, v2.position.z)
                let n0 = SIMD3<Float>(v0.normal.x, v0.normal.y, v0.normal.z)
                let n1 = SIMD3<Float>(v1.normal.x, v1.normal.y, v1.normal.z)
                let n2 = SIMD3<Float>(v2.normal.x, v2.normal.y, v2.normal.z)
                let pos = p0 * b0 + p1 * b1 + p2 * b2
                let rawN = n0 * b0 + n1 * b1 + n2 * b2
                let faceN = simd_cross(p1 - p0, p2 - p0)
                let n = simd_length(rawN) > 1e-5 ? simd_normalize(rawN) : (simd_length(faceN) > 1e-5 ? simd_normalize(faceN) : SIMD3<Float>(0, 1, 0))
                let uv = v0.uv * b0 + v1.uv * b1 + v2.uv * b2
                return (pos, n, uv)
            } else {
                let z = r0 * 2.0 - 1.0
                let phi = r1 * Float.pi * 2.0
                let rad = sqrt(max(0, 1.0 - z * z))
                let dir = SIMD3<Float>(cos(phi) * rad, z, sin(phi) * rad)
                return (dir * fallbackRadius, dir, SIMD2(r1, r0))
            }
        }

        var accepted: [(pos: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>)] = []
        accepted.reserveCapacity(targetCount)

        if !usePoisson {
            for i in 0..<targetCount {
                accepted.append(sampleCandidate(attempt: UInt64(i)))
            }
            return accepted
        }

        var grid: [GridCellKey: [Int]] = [:]
        grid.reserveCapacity(targetCount)
        let maxAttempts = min(targetCount * 24, 240_000)
        for attempt in 0..<maxAttempts {
            if accepted.count >= targetCount { break }
            let cand = sampleCandidate(attempt: UInt64(attempt))
            let cx = Int32(floor(cand.pos.x * invCell))
            let cy = Int32(floor(cand.pos.y * invCell))
            let cz = Int32(floor(cand.pos.z * invCell))

            var tooClose = false
            outer: for dx in Int32(-1)...Int32(1) {
                for dy in Int32(-1)...Int32(1) {
                    for dz in Int32(-1)...Int32(1) {
                        if let bucket = grid[GridCellKey(x: cx &+ dx, y: cy &+ dy, z: cz &+ dz)] {
                            for idx in bucket {
                                if simd_length_squared(accepted[idx].pos - cand.pos) < minDistSq {
                                    tooClose = true
                                    break outer
                                }
                            }
                        }
                    }
                }
            }
            if !tooClose {
                let newIndex = accepted.count
                accepted.append(cand)
                grid[GridCellKey(x: cx, y: cy, z: cz), default: []].append(newIndex)
            }
        }
        return accepted
    }
}
