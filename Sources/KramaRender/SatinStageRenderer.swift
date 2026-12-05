import CoreGraphics
import Foundation
import KramaCore
import Metal
import QuartzCore
import Satin
import simd

/// GPU-buffer-driven instanced Satin `Mesh` (following Satin's `FlockingRenderer` skeleton):
/// binds a compute-updated `InstanceMatrixUniforms` `MTLBuffer` directly at
/// `VertexBufferIndex.InstanceMatrixUniforms` with zero CPU matrix readback or copying.
final class GPUParticleInstancedMesh: Satin.Mesh {
    var gpuInstanceUniformsBuffer: MTLBuffer?

    override var isInstanced: Bool { true }

    override func draw(in context: RenderableDrawContext) throws {
        guard instanceCount > 0, let buf = gpuInstanceUniformsBuffer else { return }
        try context.setVertexBuffer(buf, offset: 0, index: .InstanceMatrixUniforms)
        try super.draw(in: context)
    }
}

/// Runtime options controlling the Satin PBR 3D Stage & `Render3DNode` backend.
public struct SatinStageOptions: Sendable, Equatable {
    public var shadows: Bool
    public var ibl: Bool
    public var studioFloor: Bool
    public var showSkybox: Bool
    public var exposure: Float
    public var tonemapMode: KramaTonemapMode
    public var bloom: Bool
    public var bloomIntensity: Float
    public var bloomThreshold: Float
    public var bloomRadius: Float
    public var fogDensity: Float
    public var fogColor: SIMD3<Float>
    public var fogStart: Float
    public var fogHeightFalloff: Float
    public var ssao: Bool
    public var ssaoRadius: Float
    public var ssaoIntensity: Float
    public var ssgi: Bool
    public var dof: Bool
    public var dofFocusDistance: Float
    public var dofFocusRange: Float
    public var dofMaxBlur: Float
    public var motionBlur: Bool
    public var motionBlurShutter: Float
    public var deferred: Bool
    public var oit: Bool

    public init(
        shadows: Bool = true,
        ibl: Bool = true,
        studioFloor: Bool = true,
        showSkybox: Bool = false,
        exposure: Float = 1.0,
        tonemapMode: KramaTonemapMode = .aces,
        bloom: Bool = true,
        bloomIntensity: Float = 0.25,
        bloomThreshold: Float = 1.0,
        bloomRadius: Float = 1.0,
        fogDensity: Float = 0.0,
        fogColor: SIMD3<Float> = SIMD3(0.48, 0.56, 0.66),
        fogStart: Float = 4.0,
        fogHeightFalloff: Float = 0.08,
        ssao: Bool = false,
        ssaoRadius: Float = 0.75,
        ssaoIntensity: Float = 1.0,
        ssgi: Bool = false,
        dof: Bool = false,
        dofFocusDistance: Float = 3.2,
        dofFocusRange: Float = 1.5,
        dofMaxBlur: Float = 6.0,
        motionBlur: Bool = false,
        motionBlurShutter: Float = 0.5,
        deferred: Bool = false,
        oit: Bool = false
    ) {
        self.shadows = shadows
        self.ibl = ibl
        self.studioFloor = studioFloor
        self.showSkybox = showSkybox
        self.exposure = exposure
        self.tonemapMode = tonemapMode
        self.bloom = bloom
        self.bloomIntensity = bloomIntensity
        self.bloomThreshold = bloomThreshold
        self.bloomRadius = bloomRadius
        self.fogDensity = fogDensity
        self.fogColor = fogColor
        self.fogStart = fogStart
        self.fogHeightFalloff = fogHeightFalloff
        self.ssao = ssao
        self.ssaoRadius = ssaoRadius
        self.ssaoIntensity = ssaoIntensity
        self.ssgi = ssgi
        self.dof = dof
        self.dofFocusDistance = dofFocusDistance
        self.dofFocusRange = dofFocusRange
        self.dofMaxBlur = dofMaxBlur
        self.motionBlur = motionBlur
        self.motionBlurShutter = motionBlurShutter
        self.deferred = deferred
        self.oit = oit
    }

    /// True when Satin auxiliary MRT G-buffer attachments are required (which forces 1× MSAA).
    public var needsMRT: Bool { ssao || ssgi || motionBlur || deferred }
    public var wantsPostProcess: Bool { ssao || ssgi || dof || motionBlur || fogDensity > 0.0001 }
}

/// Pinned heap storage backing a Satin `ElementBuffer` so the raw `UInt32` pointer remains valid
/// for the lifetime of the buffer without Swift array relocation.
private final class PinnedUInt32Storage {
    let buffer: UnsafeMutableBufferPointer<UInt32>

    init(_ array: [UInt32]) {
        buffer = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: array.count)
        _ = buffer.initialize(from: array)
    }

    deinit {
        buffer.deinitialize()
        buffer.deallocate()
    }
}

/// Production PBR 3D render backend powered by `Fabric-Project/Satin` (Metal).
/// Bridges Krama's `Model3DNode` (`Shape3DNode`, `CloneNode`, `Array3DNode`, `Text3DNode`, imported 3D/CAD),
/// `Light3DNode` (Directional/Point/Spot + gobo + shadows), `Environment3DNode` (HDRI IBL + Skybox),
/// `Material3DNode` (full PhysicalMaterial), and Milestone 3 Post-FX (SSAO, SSGI, Bokeh DoF, Motion Blur).
@MainActor
public final class SatinStageRenderer {
    public let sampleCount: Int
    public let enablesAOVs: Bool

    private let kramaContext: RenderContext
    private let satinContext: Satin.Context
    private let postContext: Satin.Context
    private let encoder: Satin.RenderEncoder
    private let scene: IBLScene
    private let hdrPostProcess: HDRPostProcess

    // Default studio 3-point light rig (used when no custom Light3DNodes are present)
    private let defaultKeyLight: DirectionalLight
    private let defaultFillLight: DirectionalLight
    private let defaultRimLight: DirectionalLight

    // Dynamic Light3DNode bridge
    private struct CachedLight {
        var kind: Light3DDescriptor.Kind
        var light: Satin.Light
    }
    private var dynamicLights: [NodeID: CachedLight] = [:]

    // Skybox dome (visible when showSkybox is enabled and cubemap is ready)
    private let skyboxMesh: Satin.Mesh
    private let skyboxMaterial: SkyboxMaterial

    // Shadow-catching studio floor & depth-tested reference grid / axes
    private let studioFloorMesh: Satin.Mesh
    private let studioFloorMaterial: PhysicalMaterial
    private let gridMesh: Satin.Mesh
    private let axisXMesh: Satin.Mesh
    private let axisYMesh: Satin.Mesh
    private let axisZMesh: Satin.Mesh

    // Reusable cameras
    private let primaryCamera: PerspectiveCamera
    private let orthoCamera: OrthographicCamera
    private let quadCameras: [PerspectiveCamera]

    // Offscreen HDR scene color target, refraction pre-pass, & lazy Satin Post-Processing encoders
    private var hdrColorTarget: MTLTexture?
    private var refractionEncoder: Satin.RenderEncoder?
    private var refractionBackgroundTexture: MTLTexture?
    private var fogOutputTexture: MTLTexture?
    private lazy var fogPipeline: MTLRenderPipelineState? = Self.makeAerialFogPipeline(device: kramaContext.device)
    private var currentEnvironmentTint: simd_float4 = .one
    private var ssaoEncoder: SsaoPostProcessEncoder?
    private var ssgiEncoder: SsgiPostProcessEncoder?
    private var motionBlurEncoder: MotionBlurPostProcessEncoder?
    private var dofEncoder: BokehDepthOfFieldPostProcessEncoder?
    private let postPassDescriptor = MTLRenderPassDescriptor()

    private var frameTime: FrameTime = .first()
    private var iblReady = false
    private var iblInitialized = false
    private var iblInFlight = false
    private var pendingEnvironmentTexture: MTLTexture?
    private var lastEnvRevision: UInt64 = 0
    private weak var lastEnvTexture: MTLTexture?

    private struct CachedSubmesh {
        var mesh: Satin.Mesh
        var instancedMesh: InstancedMesh?
        var gpuParticleMesh: GPUParticleInstancedMesh?
        var physicalMaterial: PhysicalMaterial
        var flatMaterial: BasicColorMaterial
        var uvMaterial: UVColorMaterial
        var normalMaterial: NormalColorMaterial
        var depthMaterial: DepthMaterial
        var baseColorRGBA: SIMD4<Float>
        var submeshMetallic: Float
        var submeshRoughness: Float
        var submeshEmissive: SIMD3<Float>
        var submeshBaseMap: MTLTexture?
        var submeshNormalMap: MTLTexture?
        var submeshRoughnessMap: MTLTexture?
        var submeshMetallicMap: MTLTexture?
        var submeshEmissiveMap: MTLTexture?
        var hasImportedMaterial: Bool = false
    }

    private struct CachedModelEntry {
        var geometryRevision: UInt64
        var instancesRevision: UInt64
        var gpuBufferGeneration: UInt64 = 0
        var isInstanced: Bool
        var topologyMode: Model3DNode.TopologyMode
        var container: Satin.Object
        var submeshes: [CachedSubmesh]
    }

    private var cache: [NodeID: CachedModelEntry] = [:]
    private var hdrTargetPool: [String: MTLTexture] = [:]
    private var loggedPostErrors: Set<String> = []

    /// Removes a deleted node's cached Satin scene hierarchy and geometry buffers.
    public func removeCachedModel(_ id: NodeID) {
        if let entry = cache.removeValue(forKey: id) {
            scene.remove(entry.container)
        }
    }

    /// Exposes cached `PhysicalMaterial` instances for a rendered node so tests can verify
    /// synced metallic, roughness, baseColor, and emissive values after `syncSceneModels`.
    internal func cachedMaterialsForTesting(nodeID: NodeID) -> [PhysicalMaterial] {
        cache[nodeID]?.submeshes.map(\.physicalMaterial) ?? []
    }

    internal static func configurePerspectiveCamera(_ cam: PerspectiveCamera, from stageCam: Stage3DCamera, aspect: Float) {
        cam.fov = Float(stageCam.fov)
        cam.aspect = max(aspect, 0.01)
        let n = max(0.005, stageCam.nearClip > 0 ? stageCam.nearClip : 0.05)
        let f = max(n + 1.0, stageCam.farClip > n ? stageCam.farClip : 150.0)
        cam.near = n
        cam.far = f
        cam.position = stageCam.eyePosition()
        cam.lookAt(target: stageCam.target, up: stageCam.cameraBasis().up)
    }

    internal func satinViewProjectionMatrixForTesting(from stageCam: Stage3DCamera, aspect: Float) -> simd_float4x4 {
        Self.configurePerspectiveCamera(primaryCamera, from: stageCam, aspect: aspect)
        return primaryCamera.viewProjectionMatrix
    }

    private func logPostErrorOnce(_ stage: String, _ error: Error) {
        if loggedPostErrors.insert(stage).inserted {
            fputs("[Krama SatinStageRenderer] \(stage) draw error: \(error)\n", stderr)
        }
    }

    public init(context: RenderContext, sampleCount: Int = 4, enableAOVs: Bool = false, alphaOit: Bool = false) {
        self.kramaContext = context
        let maxSupported = context.device.supportsTextureSampleCount(4) ? 4 : 1
        // Satin RenderEncoder auxiliary MRT outputs require sampleCount == 1; default forward uses 4× MSAA.
        let resolvedSamples = enableAOVs ? 1 : max(1, min(sampleCount, maxSupported))
        self.sampleCount = resolvedSamples
        self.enablesAOVs = enableAOVs
        self.hdrPostProcess = HDRPostProcess(device: context.device)

        let outputs: RendererOutputs = enableAOVs
            ? [.color, .albedo, .normals, .pbr, .velocity, .emissive]
            : [.color]
        let sc = Satin.Context(
            device: context.device,
            sampleCount: resolvedSamples,
            colorPixelFormat: RenderContext.hdrPixelFormat,
            depthPixelFormat: .depth32Float,
            stencilPixelFormat: .invalid,
            renderingMode: enableAOVs ? .forwardPlus : .forward,
            activeOutputs: outputs,
            alphaOitEnabled: alphaOit
        )
        self.satinContext = sc
        self.postContext = Satin.Context(
            device: context.device,
            sampleCount: 1,
            colorPixelFormat: RenderContext.hdrPixelFormat,
            depthPixelFormat: .depth32Float,
            stencilPixelFormat: .invalid,
            renderingMode: .forward,
            activeOutputs: [.color]
        )
        self.encoder = Satin.RenderEncoder(
            label: "Krama Satin PBR Stage",
            context: sc,
            sortObjects: true,
            clearColor: simd_float4(0.006, 0.007, 0.011, 1.0),
            colorLoadAction: .clear,
            colorStoreAction: .store,
            clearDepth: 0.0,
            depthLoadAction: .clear,
            depthStoreAction: .store,
            frameBufferOnly: false
        )
        self.encoder.colorMultisampleTextureStorageMode = .private
        self.encoder.depthMultisampleTextureStorageMode = .private
        self.encoder.colorStoreAction = .store
        self.encoder.depthTextureStorageMode = .private
        self.encoder.depthStoreAction = .store
        self.encoder.deferredTonemapping = .none
        self.encoder.deferredGammaCorrection = 0.0
        self.encoder.deferredExposure = 1.0
        self.scene = IBLScene(context: sc, label: "Krama Satin Scene")
        self.scene.environmentIntensity = 1.0

        // Default Studio 3-point light rig
        let key = DirectionalLight(context: sc, label: "Studio Key", color: simd_float3(1.0, 0.97, 0.93), intensity: 2.8)
        key.position = simd_float3(5.5, 8.5, 6.5)
        key.lookAt(target: .zero)
        key.castShadow = true
        key.shadow.resolution = (4096, 4096)
        key.shadow.strength = 0.72
        key.shadow.radius = 2.5
        key.shadow.bias = 0.0005
        key.shadow.normalBias = 0.015
        self.defaultKeyLight = key

        let fill = DirectionalLight(context: sc, label: "Studio Fill", color: simd_float3(0.72, 0.84, 1.0), intensity: 0.95)
        fill.position = simd_float3(-6.0, 4.0, -3.5)
        fill.lookAt(target: .zero)
        fill.castShadow = false
        self.defaultFillLight = fill

        let rim = DirectionalLight(context: sc, label: "Studio Rim", color: simd_float3(1.0, 0.92, 0.85), intensity: 0.75)
        rim.position = simd_float3(-2.5, 5.5, -7.5)
        rim.lookAt(target: .zero)
        rim.castShadow = false
        self.defaultRimLight = rim

        self.scene.add(key)
        self.scene.add(fill)
        self.scene.add(rim)

        // Skybox dome (centered on active camera each frame so horizon never clips)
        let skyGeo = SkyboxGeometry(context: sc, size: 240)
        let skyMat = SkyboxMaterial(context: sc, tonemapping: .none, gammaCorrection: 0.0)
        let sky = Satin.Mesh(context: sc, label: "Studio Skybox", geometry: skyGeo, material: skyMat)
        sky.visible = false
        sky.castShadow = false
        sky.receiveShadow = false
        self.skyboxMaterial = skyMat
        self.skyboxMesh = sky
        self.scene.add(sky)

        // Wide matte shadow-catching studio floor at y = -1.004 (140×140 avoids hard close horizon cutoffs)
        let floorGeo = PlaneGeometry(context: sc, width: 140, height: 140, widthResolution: 1, heightResolution: 1, orientation: .zx, centered: true)
        let floorMat = PhysicalMaterial(
            context: sc,
            baseColor: simd_float4(0.11, 0.125, 0.16, 1.0),
            metallic: 0.0,
            roughness: 0.92,
            specular: 0.08
        )
        let floor = Satin.Mesh(context: sc, label: "Studio Floor", geometry: floorGeo, material: floorMat)
        floor.position = simd_float3(0, -1.004, 0)
        floor.castShadow = false
        floor.receiveShadow = true
        self.studioFloorMaterial = floorMat
        self.studioFloorMesh = floor
        self.scene.add(floor)

        // Depth-tested reference grid & RGB origin axes
        let (grid, axX, axY, axZ) = Self.makeGridAndAxisMeshes(context: sc)
        self.gridMesh = grid
        self.axisXMesh = axX
        self.axisYMesh = axY
        self.axisZMesh = axZ
        self.scene.add(grid)
        self.scene.add(axX)
        self.scene.add(axY)
        self.scene.add(axZ)

        self.primaryCamera = PerspectiveCamera(context: sc, label: "Stage Primary", position: simd_float3(0, 1.5, 3.5), near: 0.05, far: 300.0, fov: 45)
        self.orthoCamera = OrthographicCamera(context: sc, label: "Stage Ortho", left: -2, right: 2, bottom: -2, top: 2, near: 0.05, far: 300.0)
        self.quadCameras = (0..<4).map { idx in
            PerspectiveCamera(context: sc, label: "Stage Quad \(idx)", position: simd_float3(0, 1.5, 3.5), near: 0.05, far: 300.0, fov: 45)
        }

        setupProceduralStudioIBL()
    }

    public var isIBLReady: Bool { iblReady }
    public var isIBLInFlight: Bool { iblInFlight || pendingEnvironmentTexture != nil }

    /// Ensure any pending `Environment3DDescriptor` texture begins baking before frame 0 renders.
    public func prewarmEnvironment(_ env: Environment3DDescriptor?, options: SatinStageOptions) {
        syncEnvironment(env, options: options, renderPass: "lit")
    }

    // Live Satin G-Buffer AOV textures (for `Render3DNode`)
    public var aovDepthTexture: MTLTexture? { encoder.depthTexture }
    public var aovNormalTexture: MTLTexture? { encoder.normalTexture }
    public var aovAlbedoTexture: MTLTexture? { encoder.albedoTexture }
    public var aovEmissiveTexture: MTLTexture? { encoder.emissiveTexture }

    // MARK: - Studio & Dynamic IBL

    private func setupProceduralStudioIBL() {
        guard !iblInitialized else { return }
        iblInitialized = true
        guard let hdri = Environment3DNode.makeProceduralHDRI(preset: .studioSoftbox, device: kramaContext.device) else { return }
        installEnvironmentTexture(hdri)
    }

    private func installEnvironmentTexture(_ tex: MTLTexture) {
        if iblInFlight {
            pendingEnvironmentTexture = tex
            return
        }
        iblInFlight = true
        let callback = Self.makeIBLReadyCallback { [weak self] succeeded in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.iblInFlight = false
                if succeeded {
                    self.iblReady = true
                    if let cube = self.scene.cubemapTexture {
                        self.skyboxMaterial.texture = cube
                    }
                }
                if let next = self.pendingEnvironmentTexture {
                    self.pendingEnvironmentTexture = nil
                    self.installEnvironmentTexture(next)
                }
            }
        }
        scene.setEnvironment(texture: tex, cubemapSize: 512, reflectionSize: 512, irradianceSize: 32, completion: callback)
    }

    nonisolated private static func makeIBLReadyCallback(_ onFinish: @escaping @Sendable (Bool) -> Void) -> (Result<Void, Error>) -> Void {
        { result in
            if case .success = result {
                onFinish(true)
            } else {
                onFinish(false)
            }
        }
    }

    // MARK: - Grid & Origin Axes in Satin Scene

    private static func makeGridAndAxisMeshes(context: Satin.Context) -> (Satin.Mesh, Satin.Mesh, Satin.Mesh, Satin.Mesh) {
        let lines = 16
        let extent: Float = 8.0
        var gridPos: [simd_float3] = []
        gridPos.reserveCapacity((lines * 2 + 1) * 4)
        for i in -lines...lines {
            let t = Float(i) / Float(lines) * extent
            gridPos.append(simd_float3(-extent, -1.0, t))
            gridPos.append(simd_float3(extent, -1.0, t))
            gridPos.append(simd_float3(t, -1.0, -extent))
            gridPos.append(simd_float3(t, -1.0, extent))
        }
        let gridGeo = Satin.Geometry(context: context, primitiveType: .line, windingOrder: .counterClockwise)
        gridGeo.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: gridPos), for: .Position)
        let gridMat = BasicColorMaterial(context: context, color: simd_float4(0.32, 0.36, 0.44, 0.48), blending: .alpha)
        let gridMesh = Satin.Mesh(context: context, label: "Stage Grid", geometry: gridGeo, material: gridMat)
        gridMesh.castShadow = false
        gridMesh.receiveShadow = false

        func makeAxis(label: String, to end: simd_float3, color: simd_float4) -> Satin.Mesh {
            let geo = Satin.Geometry(context: context, primitiveType: .line, windingOrder: .counterClockwise)
            geo.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [simd_float3(0, -0.996, 0), end]), for: .Position)
            let mat = BasicColorMaterial(context: context, color: color, blending: .disabled)
            let m = Satin.Mesh(context: context, label: label, geometry: geo, material: mat)
            m.castShadow = false
            m.receiveShadow = false
            return m
        }
        let axX = makeAxis(label: "Axis X", to: simd_float3(1.2, -0.996, 0), color: simd_float4(0.95, 0.28, 0.28, 1))
        let axY = makeAxis(label: "Axis Y", to: simd_float3(0, 0.204, 0), color: simd_float4(0.28, 0.90, 0.45, 1))
        let axZ = makeAxis(label: "Axis Z", to: simd_float3(0, -0.996, 1.2), color: simd_float4(0.32, 0.58, 0.98, 1))
        return (gridMesh, axX, axY, axZ)
    }

    // MARK: - Dynamic Lights & Environment Sync

    private static func computeAutoShadowHalfExtent(models: [Model3DNode]) -> Float {
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var found = false
        for m in models where m.visible {
            let b = m.worldBoundingBox(usingTransform: true)
            let span = b.max - b.min
            let maxSpan = max(span.x, max(span.y, span.z))
            // Ignore huge water/floor planes (> 28 m) so shadow resolution stays tight around architecture
            if maxSpan > 28.0 && span.y < 1.5 { continue }
            minB = simd_min(minB, b.min)
            maxB = simd_max(maxB, b.max)
            found = true
        }
        guard found else { return 12.0 }
        let halfSpan = max(max(abs(minB.x), abs(maxB.x)), max(abs(minB.z), abs(maxB.z)))
        return min(max(halfSpan * 1.15, 6.0), 22.0)
    }

    private func syncLights(_ descriptors: [Light3DDescriptor], models: [Model3DNode], globalShadows: Bool) {
        let enabledCustom = descriptors.filter(\.enabled)
        let useDefaultRig = enabledCustom.isEmpty
        let autoHalfExtent = Self.computeAutoShadowHalfExtent(models: models)

        defaultKeyLight.visible = useDefaultRig
        defaultFillLight.visible = useDefaultRig
        defaultRimLight.visible = useDefaultRig
        defaultKeyLight.castShadow = useDefaultRig && globalShadows
        if let orthoCam = defaultKeyLight.shadow.camera as? OrthographicCamera {
            orthoCam.update(left: -autoHalfExtent, right: autoHalfExtent, bottom: -autoHalfExtent, top: autoHalfExtent, near: 0.1, far: 80.0)
            defaultKeyLight.shadow.update(light: defaultKeyLight)
        }

        let activeIDs = Set(enabledCustom.map(\.id))
        for (id, entry) in dynamicLights where !activeIDs.contains(id) {
            scene.remove(entry.light)
            dynamicLights[id] = nil
        }

        for desc in enabledCustom {
            var entry = dynamicLights[desc.id]
            if entry == nil || entry!.kind != desc.kind {
                if let old = entry { scene.remove(old.light) }
                let created: Satin.Light
                switch desc.kind {
                case .directional:
                    let dl = DirectionalLight(context: satinContext, label: "DirLight", color: desc.color, intensity: desc.intensity)
                    dl.shadow.resolution = (4096, 4096)
                    created = dl
                case .point:
                    let pl = PointLight(context: satinContext, label: "PointLight", color: desc.color, intensity: desc.intensity, radius: desc.radius)
                    pl.shadow.resolution = (1024, 1024)
                    created = pl
                case .spot:
                    let sl = SpotLight(context: satinContext, label: "SpotLight", color: desc.color, intensity: desc.intensity, radius: desc.radius, angleInner: desc.angleInner, angleOuter: desc.angleOuter)
                    sl.shadow.resolution = (2048, 2048)
                    created = sl
                }
                scene.add(created)
                entry = CachedLight(kind: desc.kind, light: created)
                dynamicLights[desc.id] = entry
            }

            guard let light = entry?.light else { continue }
            light.visible = true
            light.color = desc.color
            // Point and Spot lights in Satin use physical inverse-square attenuation (1 / d²).
            // Scale studio intensity so normal 1–10 values read brightly at typical 3–8 m stage distances.
            light.intensity = (desc.kind == .directional) ? desc.intensity : (desc.intensity * 32.0)
            light.position = desc.position
            light.castShadow = globalShadows && desc.castShadows
            light.shadow.strength = desc.shadowStrength
            light.shadow.radius = desc.shadowRadius
            light.shadow.bias = desc.shadowBias
            light.shadow.normalBias = desc.shadowNormalBias
            if let dl = light as? DirectionalLight {
                dl.lookAt(target: desc.target)
                let halfExt = desc.shadowFrustum > 0.1 ? desc.shadowFrustum : autoHalfExtent
                let lightDist = simd_length(desc.position - desc.target)
                let nearZ = max(0.05, lightDist - halfExt * 3.0)
                let farZ = max(80.0, lightDist + halfExt * 3.5)
                if let orthoCam = dl.shadow.camera as? OrthographicCamera {
                    orthoCam.update(left: -halfExt, right: halfExt, bottom: -halfExt, top: halfExt, near: nearZ, far: farZ)
                }
                dl.shadow.update(light: dl)
            } else if let pl = light as? PointLight {
                pl.radius = desc.radius
            } else if let sl = light as? SpotLight {
                sl.radius = desc.radius
                sl.angleInner = desc.angleInner
                sl.angleOuter = desc.angleOuter
                sl.lookAt(target: desc.target)
                sl.projectionTexture = desc.goboTexture
                sl.projectionMode = .color
                sl.projectionAspect = 1.0
                let s = max(0.1, desc.goboScale)
                let rad = desc.goboRotation * .pi / 180.0
                let c = cos(rad) * s, sn = sin(rad) * s
                // Scale and rotate gobo UV around (0.5, 0.5)
                let tx = 0.5 - (0.5 * c - 0.5 * sn)
                let ty = 0.5 - (0.5 * sn + 0.5 * c)
                sl.projectionTransform = simd_float3x3(
                    SIMD3(c, sn, 0),
                    SIMD3(-sn, c, 0),
                    SIMD3(tx, ty, 1)
                )
            }
        }
    }

    private func ensureHDRTarget(width: Int, height: Int) -> MTLTexture? {
        if let tex = hdrColorTarget, tex.width == width, tex.height == height {
            return tex
        }
        let key = "\(width)x\(height)"
        if let pooled = hdrTargetPool[key], pooled.width == width, pooled.height == height {
            hdrColorTarget = pooled
            return pooled
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderContext.hdrPixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let created = kramaContext.device.makeTexture(descriptor: desc) else { return nil }
        created.label = "Krama Satin HDR Color (\(key))"
        if hdrTargetPool.count >= 6 {
            hdrTargetPool.removeAll(keepingCapacity: true)
        }
        hdrTargetPool[key] = created
        hdrColorTarget = created
        return created
    }

    private func syncEnvironment(_ env: Environment3DDescriptor?, options: SatinStageOptions, renderPass: String) {
        skyboxMaterial.tonemapping = .none
        skyboxMaterial.gammaCorrection = 0.0
        encoder.deferredTonemapping = .none
        encoder.deferredGammaCorrection = 0.0
        encoder.deferredExposure = 1.0

        if let env {
            if let tex = env.equirectTexture, (env.textureRevision != lastEnvRevision || tex !== lastEnvTexture) {
                lastEnvRevision = env.textureRevision
                lastEnvTexture = tex
                installEnvironmentTexture(tex)
            }
            let rad = env.rotationDegrees * .pi / 180.0
            let c = cos(rad), s = sin(rad)
            let rot3 = simd_float3x3(
                simd_float3(c, 0, -s),
                simd_float3(0, 1, 0),
                simd_float3(s, 0, c)
            )
            scene.reflectionTexcoordTransform = rot3
            scene.irradianceTexcoordTransform = rot3
            scene.environmentIntensity = (options.ibl && iblReady) ? env.exposure : 0.0

            // Live shader-driven IBL tinting (animates smoothly at 30fps with zero cubemap re-bake!)
            let effectiveTint: SIMD3<Float>
            if env.preset == .coastalSky {
                let skyAvg = env.skyHorizonColor * 0.60
                    + env.skyZenithColor * 0.40
                    + env.sunColor * min(max(env.sunIntensity, 0.0), 2.0) * 0.14
                effectiveTint = simd_clamp((skyAvg / 0.58) * env.tint, SIMD3(repeating: 0.0), SIMD3(repeating: 4.0))
            } else {
                effectiveTint = env.tint
            }
            currentEnvironmentTint = simd_float4(effectiveTint, 1.0)
            encoder.deferredEnvironmentTint = currentEnvironmentTint

            let isProceduralCoastal = (env.preset == .coastalSky)
            let wantSky = (options.showSkybox || env.showSkybox) && renderPass == "lit"
                && (isProceduralCoastal || (iblReady && scene.cubemapTexture != nil))
            skyboxMesh.visible = wantSky
            if wantSky {
                skyboxMaterial.proceduralSky = isProceduralCoastal
                // Exposure is applied once globally after HDR Bloom in HDRPostProcess.
                skyboxMaterial.exposure = env.exposure
                skyboxMaterial.environmentIntensity = env.exposure
                skyboxMaterial.texcoordTransform = simd_float4x4(
                    simd_float4(c, 0, -s, 0),
                    simd_float4(0, 1, 0, 0),
                    simd_float4(s, 0, c, 0),
                    simd_float4(0, 0, 0, 1)
                )
                if isProceduralCoastal {
                    skyboxMaterial.skyHorizonColor = simd_float4(env.skyHorizonColor * env.tint, 1.0)
                    skyboxMaterial.skyZenithColor = simd_float4(env.skyZenithColor * env.tint, 1.0)
                    skyboxMaterial.sunColor = simd_float4(env.sunColor * env.tint, 1.0)
                    let el = env.sunElevation * .pi / 180.0
                    let az = env.sunAzimuth * .pi / 180.0
                    let sunDir = simd_normalize(SIMD3<Float>(cos(el) * sin(az), sin(el), cos(el) * cos(az)))
                    skyboxMaterial.sunParams = simd_float4(sunDir, env.sunIntensity)
                } else {
                    skyboxMaterial.texture = scene.cubemapTexture
                }
            }
        } else {
            scene.reflectionTexcoordTransform = matrix_identity_float3x3
            scene.irradianceTexcoordTransform = matrix_identity_float3x3
            scene.environmentIntensity = (options.ibl && iblReady) ? 1.0 : 0.0
            currentEnvironmentTint = .one
            encoder.deferredEnvironmentTint = .one
            let wantSky = options.showSkybox && renderPass == "lit" && iblReady && scene.cubemapTexture != nil
            skyboxMesh.visible = wantSky
            if wantSky {
                skyboxMaterial.proceduralSky = false
                skyboxMaterial.exposure = 1.0
                skyboxMaterial.texture = scene.cubemapTexture
                skyboxMaterial.environmentIntensity = 1.0
                skyboxMaterial.texcoordTransform = matrix_identity_float4x4
            }
        }
    }

    // MARK: - Rendering

    public func render(
        models: [Model3DNode],
        splats: [SplatNode] = [],
        raymarches: [RaymarchNode] = [],
        lights: [Light3DDescriptor] = [],
        environment: Environment3DDescriptor? = nil,
        camera: Stage3DCamera,
        cameraOverride: Camera3DDescriptor? = nil,
        renderPass: String,
        showGrid: Bool,
        showAxes: Bool,
        backgroundHex: String,
        options: SatinStageOptions,
        fourView: Bool,
        applyModelTranslation: Bool = true,
        preserveUnusedCache: Bool = false,
        into colorTarget: MTLTexture,
        on commandBuffer: MTLCommandBuffer
    ) {
        let w = colorTarget.width
        let h = colorTarget.height
        guard w > 0, h > 0, let hdrTarget = ensureHDRTarget(width: w, height: h) else { return }

        let now = CACurrentMediaTime()
        frameTime = frameTime.next(time: now, hostMediaTime: now)

        let pass = renderPass.lowercased()
        let isLitPass = (pass == "lit")
        let bg = RGBColor(hex: backgroundHex) ?? RGBColor(r: 0.07, g: 0.08, b: 0.11)
        let bgR = isLitPass ? RenderContext.srgbToLinear(Float(bg.r)) : Float(bg.r)
        let bgG = isLitPass ? RenderContext.srgbToLinear(Float(bg.g)) : Float(bg.g)
        let bgB = isLitPass ? RenderContext.srgbToLinear(Float(bg.b)) : Float(bg.b)
        let clearVec = simd_float4(bgR * Float(bg.a), bgG * Float(bg.a), bgB * Float(bg.a), Float(bg.a))
        encoder.size = (Float(w), Float(h))
        encoder.setClearColor(clearVec)
        // Only allow MRT modes when this encoder was initialized with enableAOVs == true and sampleCount == 1.
        encoder.renderingMode = (options.deferred && enablesAOVs)
            ? .deferredGeometry
            : (enablesAOVs ? .forwardPlus : .forward)

        let shadowsActive = options.shadows && isLitPass
        syncLights(lights, models: models, globalShadows: shadowsActive)
        syncEnvironment(environment, options: options, renderPass: pass)

        studioFloorMesh.visible = options.studioFloor && isLitPass
        studioFloorMesh.receiveShadow = shadowsActive
        let bgLuma = max(Float(bg.r), max(Float(bg.g), Float(bg.b)))
        // Keep pitch-black studios truly black (suppress IBL & Fresnel horizon wash) while keeping
        // a subtle neutral matte albedo so direct spotlights & gobos still project clearly onto the floor.
        let darkLift: Float = bgLuma < 0.02 ? 0.04 : 0.025
        studioFloorMaterial.baseColor = simd_float4(
            RenderContext.srgbToLinear(min(1, Float(bg.r) * 1.35 + darkLift)),
            RenderContext.srgbToLinear(min(1, Float(bg.g) * 1.35 + darkLift)),
            RenderContext.srgbToLinear(min(1, Float(bg.b) * 1.35 + darkLift)),
            1.0
        )
        studioFloorMaterial.environmentIntensity = (options.ibl && iblReady)
            ? max(0.008, min(0.85, bgLuma * 2.5))
            : 0.0
        studioFloorMaterial.environmentTint = currentEnvironmentTint
        studioFloorMaterial.exposure = 1.0
        studioFloorMaterial.tonemapping = .none
        studioFloorMaterial.gammaCorrection = 0.0
        studioFloorMaterial.specular = max(0.02, min(0.25, bgLuma * 1.2))
        gridMesh.visible = showGrid
        axisXMesh.visible = showAxes
        axisYMesh.visible = showAxes
        axisZMesh.visible = showAxes

        let iblActive = options.ibl && iblReady
        syncSceneModels(
            models,
            renderPass: pass,
            shadows: shadowsActive,
            iblEnabled: iblActive,
            applyModelTranslation: applyModelTranslation,
            preserveUnusedCache: preserveUnusedCache,
            options: options
        )

        let hdrSettings = HDRPostProcessSettings(
            tonemapMode: options.tonemapMode,
            exposure: options.exposure,
            bloomEnabled: options.bloom && isLitPass,
            bloomIntensity: options.bloomIntensity,
            bloomThreshold: options.bloomThreshold,
            bloomRadius: options.bloomRadius,
            bypass: !isLitPass
        )

        func configureCamera(_ cam: PerspectiveCamera, from stageCam: Stage3DCamera, aspect: Float) {
            Self.configurePerspectiveCamera(cam, from: stageCam, aspect: aspect)
        }

        if fourView && w >= 4 && h >= 4 {
            let hw = w / 2
            let hh = h / 2
            func makeOrthoCam(yaw: Double, pitch: Double) -> Stage3DCamera {
                var c = camera; c.yaw = yaw; c.pitch = pitch; return c
            }
            configureCamera(quadCameras[0], from: camera, aspect: Float(hw) / Float(max(1, hh)))
            for case let pNode as Particles3DNode in models where pNode.visible {
                pNode.encodeSimulation(
                    on: commandBuffer,
                    applyModelTranslation: applyModelTranslation,
                    sceneDepthTexture: encoder.depthTexture,
                    cameraViewProjection: quadCameras[0].viewProjectionMatrix,
                    cameraPosition: quadCameras[0].worldPosition,
                    reverseZ: true
                )
            }
            for case let cNode as CloneNode in models where cNode.visible {
                cNode.encodeCompute(
                    on: commandBuffer,
                    parentModelMatrix: cNode.normalizedModelMatrix(includeTransform: true, includeTranslation: applyModelTranslation)
                )
            }
            let quads: [(MTLViewport, Stage3DCamera)] = [
                (MTLViewport(originX: 0, originY: 0, width: Double(hw), height: Double(hh), znear: 0, zfar: 1), camera),
                (MTLViewport(originX: Double(hw), originY: 0, width: Double(w - hw), height: Double(hh), znear: 0, zfar: 1), makeOrthoCam(yaw: 0, pitch: 89)),
                (MTLViewport(originX: 0, originY: Double(hh), width: Double(hw), height: Double(h - hh), znear: 0, zfar: 1), makeOrthoCam(yaw: 0, pitch: 0)),
                (MTLViewport(originX: Double(hw), originY: Double(hh), width: Double(w - hw), height: Double(h - hh), znear: 0, zfar: 1), makeOrthoCam(yaw: 90, pitch: 0)),
            ]
            for (idx, (vp, stageCam)) in quads.enumerated() {
                let cam = quadCameras[idx]
                configureCamera(cam, from: stageCam, aspect: Float(vp.width) / Float(max(1.0, vp.height)))
                encoder.colorLoadAction = (idx == 0) ? .clear : .load
                encoder.depthLoadAction = .clear
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].loadAction = (idx == 0) ? .clear : .load
                rpd.colorAttachments[0].storeAction = .store
                rpd.colorAttachments[0].clearColor = MTLClearColor(red: Double(clearVec.x), green: Double(clearVec.y), blue: Double(clearVec.z), alpha: Double(clearVec.w))
                try? encoder.draw(
                    frame: frameTime,
                    renderPassDescriptor: rpd,
                    commandBuffer: commandBuffer,
                    scene: scene,
                    camera: cam,
                    viewport: vp,
                    renderTarget: hdrTarget
                )
                let basis = stageCam.cameraBasis()
                for case let pNode as Particles3DNode in models where pNode.visible && pNode.rendersSpriteOrColliderOverlay {
                    pNode.encodeOverlayPass(
                        on: commandBuffer,
                        colorTarget: hdrTarget,
                        depthTexture: encoder.depthTexture,
                        viewport: vp,
                        viewProjection: cam.viewProjectionMatrix,
                        cameraPosition: cam.worldPosition,
                        cameraRight: basis.right,
                        cameraUp: basis.up,
                        cameraForward: basis.forward,
                        projectionScaleY: cam.projectionMatrix.columns.1.y,
                        nearZ: cam.near,
                        farZ: cam.far
                    )
                }
                for rNode in raymarches where rNode.visible {
                    rNode.encodeStagePass(
                        on: commandBuffer,
                        colorTarget: hdrTarget,
                        depthTexture: encoder.depthTexture,
                        viewport: vp,
                        viewProjection: cam.viewProjectionMatrix,
                        cameraPosition: cam.worldPosition,
                        nearZ: cam.near,
                        farZ: cam.far
                    )
                }
                for sNode in splats {
                    sNode.encodeStagePass(
                        on: commandBuffer,
                        colorTarget: hdrTarget,
                        depthTexture: encoder.depthTexture,
                        viewport: vp,
                        viewProjection: cam.viewProjectionMatrix,
                        cameraPosition: cam.worldPosition,
                        cameraRight: basis.right,
                        cameraUp: basis.up,
                        cameraForward: basis.forward
                    )
                }
            }
            hdrPostProcess.encode(hdrSource: hdrTarget, into: colorTarget, settings: hdrSettings, commandBuffer: commandBuffer)
            return
        }

        // Single-view path (supports full Milestone 3 Post-FX chain + Jimenez HDR Bloom + ACES/AgX)
        let vp = MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1)
        let aspect = max(Float(w) / Float(max(1, h)), 0.01)
        let activeCamera: Satin.Camera
        if let camDesc = cameraOverride {
            let eye = camDesc.eyePosition
            let tgt = camDesc.target
            let up = Stage3DCamera.from(camDesc).cameraBasis().up
            switch camDesc.projection {
            case .perspective:
                primaryCamera.fov = camDesc.fov
                primaryCamera.aspect = aspect
                primaryCamera.near = camDesc.near
                primaryCamera.far = camDesc.far
                primaryCamera.position = eye
                primaryCamera.lookAt(target: tgt, up: up)
                activeCamera = primaryCamera
            case .orthographic:
                let halfH = max(0.05, camDesc.orthoScale * 0.5)
                let halfW = halfH * aspect
                orthoCamera.update(left: -halfW, right: halfW, bottom: -halfH, top: halfH, near: camDesc.near, far: camDesc.far)
                orthoCamera.position = eye
                orthoCamera.lookAt(target: tgt, up: up)
                activeCamera = orthoCamera
            }
        } else {
            configureCamera(primaryCamera, from: camera, aspect: aspect)
            activeCamera = primaryCamera
        }
        encoder.colorLoadAction = .clear
        encoder.depthLoadAction = .clear

        // Step GPU particle simulations (FlockingRenderer pattern) before drawing the Satin scene
        for case let pNode as Particles3DNode in models where pNode.visible {
            pNode.encodeSimulation(
                on: commandBuffer,
                applyModelTranslation: applyModelTranslation,
                sceneDepthTexture: encoder.depthTexture,
                cameraViewProjection: activeCamera.viewProjectionMatrix,
                cameraPosition: activeCamera.worldPosition,
                reverseZ: true
            )
        }
        // Evaluate GPU CloneNode layouts & falloff modifiers directly into Satin instance buffers
        for case let cNode as CloneNode in models where cNode.visible {
            cNode.encodeCompute(
                on: commandBuffer,
                parentModelMatrix: cNode.normalizedModelMatrix(includeTransform: true, includeTranslation: applyModelTranslation)
            )
        }

        // Keep skybox centered on active camera so distant horizon never clips
        skyboxMesh.position = activeCamera.position

        // Screen-space transmission / refraction pre-pass for glass & quartz materials (`transmission > 0`)
        // Rendered at half resolution (#10) since refraction mipmaps blur the background anyway.
        let transmissiveIDs: [NodeID] = isLitPass
            ? models.filter { $0.visible && ($0.materialOverride?.transmission ?? 0) > 0.001 }.map(\.id)
            : []
        if !transmissiveIDs.isEmpty {
            let refW = max(1, w / 2)
            let refH = max(1, h / 2)
            let refTex = ensureRefractionTexture(width: refW, height: refH)
            let refEnc = ensureRefractionEncoder()
            if let refTex {
                for id in transmissiveIDs { cache[id]?.container.visible = false }
                refEnc.size = (Float(refW), Float(refH))
                refEnc.setClearColor(clearVec)
                refEnc.colorLoadAction = .clear
                refEnc.depthLoadAction = .clear
                let refRpd = MTLRenderPassDescriptor()
                refRpd.colorAttachments[0].loadAction = .clear
                refRpd.colorAttachments[0].storeAction = .store
                refRpd.colorAttachments[0].clearColor = MTLClearColor(red: Double(clearVec.x), green: Double(clearVec.y), blue: Double(clearVec.z), alpha: Double(clearVec.w))
                let refViewport = MTLViewport(originX: 0, originY: 0, width: Double(refW), height: Double(refH), znear: 0, zfar: 1)
                do {
                    try refEnc.draw(
                        frame: frameTime,
                        renderPassDescriptor: refRpd,
                        commandBuffer: commandBuffer,
                        scene: scene,
                        camera: activeCamera,
                        viewport: refViewport,
                        renderTarget: refTex
                    )
                } catch {
                    logPostErrorOnce("refraction", error)
                }
                if let blit = commandBuffer.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: refTex)
                    blit.endEncoding()
                }
                let refVP = activeCamera.viewProjectionMatrix
                for id in transmissiveIDs {
                    if let entry = cache[id] {
                        entry.container.visible = true
                        for sub in entry.submeshes {
                            sub.physicalMaterial.refractionTexture = refTex
                            sub.physicalMaterial.refractionViewProjection = refVP
                        }
                    }
                }
            }
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: Double(clearVec.x), green: Double(clearVec.y), blue: Double(clearVec.z), alpha: Double(clearVec.w))
        do {
            try encoder.draw(
                frame: frameTime,
                renderPassDescriptor: rpd,
                commandBuffer: commandBuffer,
                scene: scene,
                camera: activeCamera,
                viewport: vp,
                renderTarget: hdrTarget
            )
        } catch {
            fputs("[Krama SatinStageRenderer] encoder.draw error: \(error)\n", stderr)
        }

        let activeStageCam = cameraOverride.map(Stage3DCamera.from) ?? camera
        let camBasis = activeStageCam.cameraBasis()
        for case let pNode as Particles3DNode in models where pNode.visible && pNode.rendersSpriteOrColliderOverlay {
            pNode.encodeOverlayPass(
                on: commandBuffer,
                colorTarget: hdrTarget,
                depthTexture: encoder.depthTexture,
                viewport: vp,
                viewProjection: activeCamera.viewProjectionMatrix,
                cameraPosition: activeCamera.worldPosition,
                cameraRight: camBasis.right,
                cameraUp: camBasis.up,
                cameraForward: camBasis.forward,
                projectionScaleY: activeCamera.projectionMatrix.columns.1.y,
                nearZ: activeCamera.near,
                farZ: activeCamera.far
            )
        }
        for rNode in raymarches where rNode.visible {
            rNode.encodeStagePass(
                on: commandBuffer,
                colorTarget: hdrTarget,
                depthTexture: encoder.depthTexture,
                viewport: vp,
                viewProjection: activeCamera.viewProjectionMatrix,
                cameraPosition: activeCamera.worldPosition,
                nearZ: activeCamera.near,
                farZ: activeCamera.far
            )
        }
        for sNode in splats {
            sNode.encodeStagePass(
                on: commandBuffer,
                colorTarget: hdrTarget,
                depthTexture: encoder.depthTexture,
                viewport: vp,
                viewProjection: activeCamera.viewProjectionMatrix,
                cameraPosition: activeCamera.worldPosition,
                cameraRight: camBasis.right,
                cameraUp: camBasis.up,
                cameraForward: camBasis.forward
            )
        }

        var currentColor: MTLTexture = hdrTarget
        if options.wantsPostProcess && isLitPass {
            let sizeF = (Float(w), Float(h))

            if options.ssao, enablesAOVs, let depthTex = encoder.depthTexture, let normTex = encoder.normalTexture {
                let ssao = ssaoEncoder ?? {
                    let e = SsaoPostProcessEncoder(context: postContext)
                    ssaoEncoder = e
                    return e
                }()
                ssao.resolutionScale = 1.0
                ssao.quality = 3
                ssao.resize(size: sizeF, scaleFactor: 1.0)
                ssao.colorTexture = currentColor
                ssao.depthTexture = depthTex
                ssao.normalTexture = normTex
                ssao.sceneCamera = activeCamera
                ssao.radius = options.ssaoRadius
                ssao.intensity = options.ssaoIntensity
                do {
                    try ssao.draw(frame: frameTime, renderPassDescriptor: postPassDescriptor, commandBuffer: commandBuffer)
                    if let out = ssao.outputTexture { currentColor = out }
                } catch {
                    logPostErrorOnce("ssao", error)
                }
            }

            if options.ssgi,
               enablesAOVs,
               let depthTex = encoder.depthTexture,
               let normTex = encoder.normalTexture,
               let albTex = encoder.albedoTexture,
               let pbrTex = encoder.pbrTexture {
                let ssgi = ssgiEncoder ?? {
                    let e = SsgiPostProcessEncoder(context: postContext)
                    ssgiEncoder = e
                    return e
                }()
                ssgi.resize(size: sizeF, scaleFactor: 1.0)
                ssgi.colorTexture = currentColor
                ssgi.depthTexture = depthTex
                ssgi.normalTexture = normTex
                ssgi.albedoTexture = albTex
                ssgi.pbrTexture = pbrTex
                ssgi.sceneCamera = activeCamera
                do {
                    try ssgi.draw(frame: frameTime, renderPassDescriptor: postPassDescriptor, commandBuffer: commandBuffer)
                    if let out = ssgi.outputTexture { currentColor = out }
                } catch {
                    logPostErrorOnce("ssgi", error)
                }
            }

            if options.fogDensity > 0.0001, let depthTex = encoder.depthTexture {
                if fogOutputTexture == nil || fogOutputTexture?.width != w || fogOutputTexture?.height != h {
                    let fd = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: RenderContext.hdrPixelFormat,
                        width: max(1, w),
                        height: max(1, h),
                        mipmapped: false
                    )
                    fd.usage = [.renderTarget, .shaderRead]
                    fd.storageMode = .private
                    fogOutputTexture = kramaContext.device.makeTexture(descriptor: fd)
                }
                if let fogOut = fogOutputTexture, fogPipeline != nil {
                    encodeAerialFog(
                        color: currentColor,
                        depth: depthTex,
                        into: fogOut,
                        camera: activeCamera,
                        options: options,
                        commandBuffer: commandBuffer
                    )
                    currentColor = fogOut
                }
            }

            if options.motionBlur, enablesAOVs, let velTex = encoder.velocityTexture {
                let mb = motionBlurEncoder ?? {
                    let e = MotionBlurPostProcessEncoder(context: postContext)
                    motionBlurEncoder = e
                    return e
                }()
                mb.resize(size: sizeF, scaleFactor: 1.0)
                mb.colorTexture = currentColor
                mb.velocityTexture = velTex
                mb.depthTexture = encoder.depthTexture
                mb.motionBlurMaterial.shutterAngle = options.motionBlurShutter
                do {
                    try mb.draw(frame: frameTime, renderPassDescriptor: postPassDescriptor, commandBuffer: commandBuffer)
                    if let out = mb.outputTexture { currentColor = out }
                } catch {
                    logPostErrorOnce("motionBlur", error)
                }
            }

            if options.dof, let depthTex = encoder.depthTexture {
                let dof = dofEncoder ?? {
                    let e = BokehDepthOfFieldPostProcessEncoder(context: postContext)
                    dofEncoder = e
                    return e
                }()
                dof.resize(size: sizeF, scaleFactor: 1.0)
                dof.colorTexture = currentColor
                dof.depthTexture = depthTex
                dof.sceneCamera = activeCamera
                dof.focusDistance = options.dofFocusDistance
                dof.focusRange = options.dofFocusRange
                dof.maxBlurRadius = options.dofMaxBlur
                do {
                    try dof.draw(frame: frameTime, renderPassDescriptor: postPassDescriptor, commandBuffer: commandBuffer)
                    if let out = dof.outputTexture { currentColor = out }
                } catch {
                    logPostErrorOnce("dof", error)
                }
            }
        }

        // Strict final HDR order: Bloom (rgba16Float) -> Tone Mapping (ACES / AgX) & Exposure -> 8-bit sRGB
        hdrPostProcess.encode(
            hdrSource: currentColor,
            into: colorTarget,
            settings: hdrSettings,
            commandBuffer: commandBuffer
        )
    }

    // MARK: - Model3DNode -> Satin Scene Bridge

    private func syncSceneModels(
        _ models: [Model3DNode],
        renderPass: String,
        shadows: Bool,
        iblEnabled: Bool,
        applyModelTranslation: Bool = true,
        preserveUnusedCache: Bool = false,
        options: SatinStageOptions
    ) {
        let visibleModels = models.filter(\.visible)
        let activeIDs = Set(visibleModels.map(\.id))

        for (id, entry) in cache where !activeIDs.contains(id) {
            if preserveUnusedCache {
                entry.container.visible = false
            } else {
                scene.remove(entry.container)
                cache[id] = nil
            }
        }

        let pass = renderPass.lowercased()

        for model in visibleModels {
            let cloneNode = model as? CloneNode
            cloneNode?.ensureGPUBuffers()
            let wantsInstancing = cloneNode != nil || model.wantsInstancingForSatin
            let rev = model.outputGeometryRevision
            let instRev = model.gpuInstancesRevision
            let gpuBufGen = cloneNode?.gpuBufferGeneration ?? 0

            var entry = cache[model.id]
            if entry == nil
                || entry!.geometryRevision != rev
                || entry!.isInstanced != wantsInstancing
                || entry!.topologyMode != model.topologyMode
                || entry!.gpuBufferGeneration != gpuBufGen {
                if let old = entry { scene.remove(old.container) }
                let instanceMatrices = (wantsInstancing && cloneNode == nil) ? model.currentInstanceMatricesForSatin() : nil
                let built = buildEntry(for: model, instanceMatrices: instanceMatrices)
                scene.add(built.container)
                cache[model.id] = built
                entry = built
            } else if wantsInstancing, cloneNode == nil, entry!.instancesRevision != instRev,
                      let matrices = model.currentInstanceMatricesForSatin() {
                for sub in entry!.submeshes {
                    sub.instancedMesh?.setInstanceMatrices(matrices)
                }
                entry!.instancesRevision = instRev
                cache[model.id] = entry
            }

            guard let current = entry else { continue }
            if let pNode = model as? Particles3DNode {
                current.container.visible = pNode.rendersInstancedMeshInSatin
                current.container.localMatrix = matrix_identity_float4x4
                for sub in current.submeshes {
                    sub.gpuParticleMesh?.instanceCount = pNode.capacity
                    sub.gpuParticleMesh?.gpuInstanceUniformsBuffer = pNode.satinInstanceUniformsBuffer
                }
            } else if let cNode = cloneNode {
                current.container.visible = true
                current.container.localMatrix = matrix_identity_float4x4
                for sub in current.submeshes {
                    sub.gpuParticleMesh?.instanceCount = cNode.activeInstanceCount
                    sub.gpuParticleMesh?.gpuInstanceUniformsBuffer = cNode.satinInstanceUniformsBuffer
                }
            } else {
                current.container.visible = true
                current.container.localMatrix = model.normalizedModelMatrix(includeTransform: true, includeTranslation: applyModelTranslation)
            }

            let matOverride = model.materialOverride
            let baseTint = RGBColor(hex: model.baseColorHex) ?? RGBColor(r: 0.9, g: 0.92, b: 0.94, a: 1.0)
            let emCol = RGBColor(hex: model.emissiveHex) ?? RGBColor(r: 0, g: 0, b: 0, a: 1)
            let wired = model.currentWiredTextures
            let isWire = (pass == "wireframe") || model.wireframe || model.viewportMode == .wireframe || (matOverride?.wireframe ?? false)
            let cull: MTLCullMode = (matOverride?.doubleSided ?? model.doubleSided) ? .none : .back

            for sub in current.submeshes {
                let targetMesh: Satin.Mesh = sub.gpuParticleMesh ?? sub.instancedMesh ?? sub.mesh
                targetMesh.cullMode = cull
                targetMesh.triangleFillMode = isWire ? .lines : .fill
                targetMesh.castShadow = shadows && !isWire && model.topologyMode != .points
                targetMesh.receiveShadow = shadows && !isWire && model.topologyMode != .points

                let baseTintLin = RenderContext.srgbToLinear3(SIMD3(Float(baseTint.r), Float(baseTint.g), Float(baseTint.b)))
                let effBase = matOverride.map { RenderContext.srgbToLinear4($0.baseColor) } ?? simd_float4(
                    sub.baseColorRGBA.x * baseTintLin.x,
                    sub.baseColorRGBA.y * baseTintLin.y,
                    sub.baseColorRGBA.z * baseTintLin.z,
                    sub.baseColorRGBA.w * Float(baseTint.a)
                )
                let effMet: Float
                let effRough: Float
                if let ov = matOverride {
                    effMet = ov.metallic
                    effRough = ov.roughness
                } else if sub.hasImportedMaterial {
                    effMet = min(1.0, max(0.0, sub.submeshMetallic))
                    effRough = min(1.0, max(0.04, sub.submeshRoughness))
                } else {
                    effMet = min(1.0, max(0.0, Float(model.metallic)))
                    effRough = min(1.0, max(0.04, Float(model.roughness)))
                }
                let emStr = Float(model.emissiveStrength)
                let emLin = RenderContext.srgbToLinear3(SIMD3(Float(emCol.r), Float(emCol.g), Float(emCol.b))) * emStr + sub.submeshEmissive
                let effEm = simd_float4(emLin.x, emLin.y, emLin.z, 1.0)

                switch pass {
                case "uv":
                    targetMesh.material = sub.uvMaterial
                case "normals", "normal":
                    targetMesh.material = sub.normalMaterial
                case "depth":
                    sub.depthMaterial.color = true
                    targetMesh.material = sub.depthMaterial
                case "depth_matte":
                    sub.depthMaterial.color = false
                    targetMesh.material = sub.depthMaterial
                case "albedo":
                    sub.flatMaterial.color = effBase
                    targetMesh.material = sub.flatMaterial
                case "roughness":
                    sub.flatMaterial.color = simd_float4(effRough, effRough, effRough, 1.0)
                    targetMesh.material = sub.flatMaterial
                case "metallic":
                    sub.flatMaterial.color = simd_float4(effMet, effMet, effMet, 1.0)
                    targetMesh.material = sub.flatMaterial
                case "wireframe":
                    sub.flatMaterial.color = simd_float4(0.75, 0.86, 1.0, 1.0)
                    targetMesh.material = sub.flatMaterial
                default:
                    let pbr = sub.physicalMaterial
                    if let ov = matOverride {
                        Material3DNode.apply(descriptor: ov, to: pbr, iblIntensity: iblEnabled ? Float(model.iblIntensity) : 0.0)
                        if ov.transmission <= 0.001 {
                            pbr.refractionTexture = nil
                        }
                    } else {
                        // Bind textures first so Satin's `StandardMaterial.setTexture` does not reset baseColor/emissive factors to 1.0.
                        let rawBase = wired["baseColor"] ?? sub.submeshBaseMap
                        let rawEm = wired["emissive"] ?? sub.submeshEmissiveMap
                        pbr.setTexture(rawBase.map { RenderContext.srgbTextureView(for: $0) }, type: .baseColor)
                        pbr.setTexture(wired["normal"] ?? sub.submeshNormalMap, type: .normal)
                        pbr.setTexture(wired["roughness"] ?? sub.submeshRoughnessMap, type: .roughness)
                        pbr.setTexture(wired["metallic"] ?? sub.submeshMetallicMap, type: .metallic)
                        pbr.setTexture(rawEm.map { RenderContext.srgbTextureView(for: $0) }, type: .emissive)
                        pbr.setTexture(nil, type: .occlusion)

                        pbr.baseColor = effBase
                        pbr.metallic = effMet
                        pbr.roughness = effRough
                        pbr.emissiveColor = effEm
                        pbr.clearcoat = 0.0
                        pbr.transmission = 0.0
                        pbr.refractionTexture = nil
                        pbr.subsurface = 0.0
                        pbr.sheen = 0.0
                        pbr.anisotropic = 0.0
                        pbr.environmentIntensity = iblEnabled ? Float(model.iblIntensity) : 0.0
                    }
                    pbr.environmentTint = currentEnvironmentTint
                    pbr.exposure = 1.0
                    pbr.tonemapping = .none
                    pbr.gammaCorrection = 0.0
                    targetMesh.material = pbr
                }
            }
        }
    }

    private func buildEntry(for model: Model3DNode, instanceMatrices: [simd_float4x4]?) -> CachedModelEntry {
        let container = Satin.Object(context: satinContext, label: "Model-\(model.id.raw.uuidString.prefix(6))")
        var cachedSubs: [CachedSubmesh] = []
        let sceneData = model.scene

        guard !sceneData.vertices.isEmpty else {
            return CachedModelEntry(
                geometryRevision: model.outputGeometryRevision,
                instancesRevision: model.gpuInstancesRevision,
                isInstanced: instanceMatrices != nil,
                topologyMode: model.topologyMode,
                container: container,
                submeshes: []
            )
        }

        var positions: [simd_float3] = []
        var normals: [simd_float3] = []
        var uvs: [simd_float2] = []
        positions.reserveCapacity(sceneData.vertices.count)
        normals.reserveCapacity(sceneData.vertices.count)
        uvs.reserveCapacity(sceneData.vertices.count)
        for v in sceneData.vertices {
            positions.append(simd_float3(v.position.x, v.position.y, v.position.z))
            normals.append(simd_float3(v.normal.x, v.normal.y, v.normal.z))
            uvs.append(v.uv)
        }

        let isPointCloud = sceneData.indices.isEmpty
        let primType: MTLPrimitiveType = (model.topologyMode == .points || isPointCloud) ? .point : .triangle
        let submeshesToBuild: [ModelSubmesh] = sceneData.submeshes.isEmpty
            ? [ModelSubmesh(indexOffset: 0, indexCount: sceneData.indices.count, materialIndex: 0)]
            : sceneData.submeshes

        // Build one shared vertex attribute set per model (#6) and give each submesh only its own index slice.
        let sharedPosAttr = Float3BufferAttribute(defaultValue: .zero, data: positions)
        let sharedNormAttr = Float3BufferAttribute(defaultValue: simd_float3(0, 1, 0), data: normals)
        let sharedUVAttr = Float2BufferAttribute(defaultValue: .zero, data: uvs)
        // Zero-copy GPU vertex buffer binding for Displace3DNode & Trail3DNode (animates on GPU without rebuilding Satin meshes!)
        if let disp = model as? Displace3DNode,
           let posBuf = disp.gpuPositionBuffer,
           let normBuf = disp.gpuNormalBuffer,
           disp.gpuVertexCount == positions.count {
            sharedPosAttr.buffer = posBuf
            sharedPosAttr.needsUpdate = false
            sharedNormAttr.buffer = normBuf
            sharedNormAttr.needsUpdate = false
        } else if let trail = model as? Trail3DNode,
                  let posBuf = trail.gpuPositionBuffer,
                  let normBuf = trail.gpuNormalBuffer,
                  trail.gpuVertexCount == positions.count {
            sharedPosAttr.buffer = posBuf
            sharedPosAttr.needsUpdate = false
            sharedNormAttr.buffer = normBuf
            sharedNormAttr.needsUpdate = false
        }

        let cloneNode = model as? CloneNode
        let sharedCloneColorAttr: Float4BufferAttribute? = {
            guard let cNode = cloneNode, let colorBuf = cNode.satinInstanceColorBuffer else { return nil }
            let attr = Float4BufferAttribute(
                defaultValue: simd_float4(1, 1, 1, 1),
                data: [simd_float4(1, 1, 1, 1)],
                stepRate: 1,
                stepFunction: .perInstance
            )
            attr.buffer = colorBuf
            attr.needsUpdate = false
            return attr
        }()

        for (idx, sub) in submeshesToBuild.enumerated() {
            let geo = Satin.Geometry(context: satinContext, primitiveType: primType, windingOrder: .counterClockwise)
            geo.addAttribute(sharedPosAttr, for: .Position)
            geo.addAttribute(sharedNormAttr, for: .Normal)
            geo.addAttribute(sharedUVAttr, for: .Texcoord)
            if let colorAttr = sharedCloneColorAttr {
                geo.addAttribute(colorAttr, for: .Color)
            }

            if primType == .triangle && sub.indexCount > 0 {
                let start = max(0, min(sub.indexOffset, sceneData.indices.count))
                let end = max(start, min(sub.indexOffset + sub.indexCount, sceneData.indices.count))
                let slice = Array(sceneData.indices[start..<end])
                if !slice.isEmpty {
                    let storage = PinnedUInt32Storage(slice)
                    if let rawPtr = storage.buffer.baseAddress {
                        geo.setElements(ElementBuffer(type: .uint32, data: rawPtr, count: slice.count, source: storage))
                    }
                }
            }

            let mat: ModelMaterial = (sub.materialIndex >= 0 && sub.materialIndex < sceneData.materials.count)
                ? sceneData.materials[sub.materialIndex]
                : ModelMaterial()
            let pbr = PhysicalMaterial(
                context: satinContext,
                baseColor: mat.baseColorFactor,
                metallic: mat.metallicFactor,
                roughness: max(0.04, mat.roughnessFactor),
                specular: 0.5,
                emissiveColor: simd_float4(mat.emissiveFactor, 1.0)
            )
            pbr.tonemapping = .none
            pbr.gammaCorrection = 0.0
            pbr.exposure = 1.0
            let flat = BasicColorMaterial(context: satinContext, color: mat.baseColorFactor)
            let uvMat = UVColorMaterial(context: satinContext)
            let normalMat = NormalColorMaterial(context: satinContext, true)
            let depthMat = DepthMaterial(context: satinContext, color: true, invert: false)

            let mesh: Satin.Mesh
            let instMesh: InstancedMesh?
            let gpuParticleMesh: GPUParticleInstancedMesh?
            if let pNode = model as? Particles3DNode {
                let gm = GPUParticleInstancedMesh(context: satinContext, label: "ParticleSub-\(idx)", geometry: geo, material: pbr)
                gm.instanceCount = pNode.capacity
                gm.gpuInstanceUniformsBuffer = pNode.satinInstanceUniformsBuffer
                mesh = gm
                instMesh = nil
                gpuParticleMesh = gm
            } else if let cNode = cloneNode {
                let gm = GPUParticleInstancedMesh(context: satinContext, label: "CloneSub-\(idx)", geometry: geo, material: pbr)
                gm.instanceCount = cNode.activeInstanceCount
                gm.gpuInstanceUniformsBuffer = cNode.satinInstanceUniformsBuffer
                mesh = gm
                instMesh = nil
                gpuParticleMesh = gm
            } else if let matrices = instanceMatrices, !matrices.isEmpty {
                let im = InstancedMesh(context: satinContext, label: "InstSub-\(idx)", geometry: geo, material: pbr, count: matrices.count)
                im.setInstanceMatrices(matrices)
                mesh = im
                instMesh = im
                gpuParticleMesh = nil
            } else {
                mesh = Satin.Mesh(context: satinContext, label: "Sub-\(idx)", geometry: geo, material: pbr)
                instMesh = nil
                gpuParticleMesh = nil
            }
            mesh.castShadow = true
            mesh.receiveShadow = true
            container.add(mesh)

            cachedSubs.append(CachedSubmesh(
                mesh: mesh,
                instancedMesh: instMesh,
                gpuParticleMesh: gpuParticleMesh,
                physicalMaterial: pbr,
                flatMaterial: flat,
                uvMaterial: uvMat,
                normalMaterial: normalMat,
                depthMaterial: depthMat,
                baseColorRGBA: mat.baseColorFactor,
                submeshMetallic: mat.metallicFactor,
                submeshRoughness: mat.roughnessFactor,
                submeshEmissive: mat.emissiveFactor,
                submeshBaseMap: mat.baseColorMap,
                submeshNormalMap: mat.normalMap,
                submeshRoughnessMap: mat.roughnessMap,
                submeshMetallicMap: mat.metallicMap,
                submeshEmissiveMap: mat.emissiveMap,
                hasImportedMaterial: mat.hasImportedPBR
            ))
        }

        return CachedModelEntry(
            geometryRevision: model.outputGeometryRevision,
            instancesRevision: model.gpuInstancesRevision,
            gpuBufferGeneration: cloneNode?.gpuBufferGeneration ?? 0,
            isInstanced: cloneNode != nil || instanceMatrices != nil,
            topologyMode: model.topologyMode,
            container: container,
            submeshes: cachedSubs
        )
    }

    // MARK: - Refraction Pre-Pass & Aerial Perspective Fog

    private func ensureRefractionTexture(width: Int, height: Int) -> MTLTexture? {
        if let tex = refractionBackgroundTexture, tex.width == width, tex.height == height {
            return tex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderContext.hdrPixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: true
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        refractionBackgroundTexture = kramaContext.device.makeTexture(descriptor: desc)
        refractionBackgroundTexture?.label = "Krama Refraction Background"
        return refractionBackgroundTexture
    }

    private func ensureRefractionEncoder() -> Satin.RenderEncoder {
        if let refractionEncoder { return refractionEncoder }
        let enc = Satin.RenderEncoder(
            label: "Krama Satin Refraction Pass",
            context: satinContext,
            sortObjects: true,
            clearColor: simd_float4(0.006, 0.007, 0.011, 1.0),
            colorLoadAction: .clear,
            colorStoreAction: .store,
            clearDepth: 0.0,
            depthLoadAction: .clear,
            depthStoreAction: .dontCare,
            frameBufferOnly: false
        )
        enc.renderingMode = .forward
        enc.colorMultisampleTextureStorageMode = .private
        enc.depthMultisampleTextureStorageMode = .private
        enc.colorStoreAction = .store
        enc.depthTextureStorageMode = .private
        self.refractionEncoder = enc
        return enc
    }

    private struct AerialFogUniforms {
        var invViewProj: simd_float4x4
        var cameraPos: SIMD4<Float>
        var fogColorAndDensity: SIMD4<Float> // rgb = linear fog color, w = density
        var fogParams: SIMD4<Float>          // x = start, y = heightFalloff, z = 0, w = 0
    }

    private func encodeAerialFog(
        color: MTLTexture,
        depth: MTLTexture,
        into target: MTLTexture,
        camera: Satin.Camera,
        options: SatinStageOptions,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let pso = fogPipeline else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let viewProj = camera.projectionMatrix * camera.viewMatrix
        let invVP = viewProj.inverse
        let fc = RenderContext.srgbToLinear3(options.fogColor)
        var u = AerialFogUniforms(
            invViewProj: invVP,
            cameraPos: SIMD4(camera.worldPosition, 1.0),
            fogColorAndDensity: SIMD4(fc.x, fc.y, fc.z, options.fogDensity),
            fogParams: SIMD4(options.fogStart, options.fogHeightFalloff, 0, 0)
        )
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(color, index: 0)
        enc.setFragmentTexture(depth, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<AerialFogUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private static func makeAerialFogPipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        guard let lib = try? device.makeLibrary(source: aerialFogMetalSource, options: nil),
              let vs = lib.makeFunction(name: "fogVS"),
              let fs = lib.makeFunction(name: "fogFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.hdrPixelFormat
        return try? device.makeRenderPipelineState(descriptor: d)
    }

    private nonisolated static let aerialFogMetalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct FogV { float4 pos [[position]]; float2 uv; };
    struct FogUniforms {
        float4x4 invViewProj;
        float4 cameraPos;
        float4 fogColorAndDensity;
        float4 fogParams;
    };
    vertex FogV fogVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        FogV o;
        o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }
    fragment float4 fogFS(
        FogV in [[stage_in]],
        texture2d<float> colorTex [[texture(0)]],
        depth2d<float> depthTex [[texture(1)]],
        constant FogUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler cs(address::clamp_to_edge, filter::nearest);
        float4 src = colorTex.sample(cs, in.uv);
        float rawDepth = depthTex.sample(cs, in.uv);
        // Reverse-Z depth == 0.0 means skybox / background: keep sky gradient crisp
        if (rawDepth <= 1.0e-6f) {
            return src;
        }
        float4 clipPos = float4(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f, rawDepth, 1.0f);
        float4 worldH = u.invViewProj * clipPos;
        float3 worldPos = worldH.xyz / max(abs(worldH.w), 1.0e-5f);
        float dist = length(worldPos - u.cameraPos.xyz);
        float effDist = max(dist - u.fogParams.x, 0.0f);
        float density = max(u.fogColorAndDensity.w, 0.0f);
        float distFog = 1.0f - exp(-effDist * density);
        float falloff = max(u.fogParams.y, 0.0f);
        float heightAtten = falloff > 1.0e-4f ? exp(-max(worldPos.y + 1.0f, 0.0f) * falloff) : 1.0f;
        float fogFactor = clamp(distFog * mix(1.0f, heightAtten, 0.65f), 0.0f, 1.0f);

        // Operates directly in linear HDR rgba16Float without gamma round-trip
        float3 mixedLin = mix(max(src.rgb, 0.0f), u.fogColorAndDensity.rgb, fogFactor);
        return float4(mixedLin, src.a);
    }
    """
}
