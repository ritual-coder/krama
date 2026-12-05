import Foundation
import KramaCore
import Metal
import QuartzCore
import Satin
import simd

/// Spatial **Render 3D** node (`render3d`): a full Patchbay Satin PBR render engine outputting
/// Beauty (`out`) plus live GPU AOVs (`depth`, `normal`, `albedo`, `emissive`) with real-time
/// Shadows, Studio/Custom HDRI IBL, Skybox, Forward+/Deferred mode, SSAO, SSGI, Bokeh Depth of Field,
/// and Motion Blur — ready to wire directly into `Blend`, `Mask`, `Mix`, `Surface Warp`, `Syphon/NDI Out`, or recording.
@MainActor
public final class Render3DNode: CanvasNode, TextureInputNode, GeometryInputNode, MultiOutputTextureNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["geometry"]
    public static let dataInputPortNames: [String] = ["camera", "material"]
    public static let textureInputPortNames: [String] = ["env"]
    public static let outputPortNames: [String] = ["out", "depth", "normal", "albedo", "emissive"]

    public static let resolutionPresets: [(label: String, width: Int, height: Int)] = [
        ("1280×720 (16:9)", 1280, 720),
        ("1920×1080 (16:9)", 1920, 1080),
        ("1080×1080 (1:1 Square)", 1080, 1080),
        ("1080×1920 (9:16 Vertical)", 1080, 1920),
        ("1440×1080 (4:3)", 1440, 1080),
        ("1920×816 (2.35:1 Cinema)", 1920, 816),
        ("Custom", 1280, 720),
    ]

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string("Forward+"),
        "resolution": .string("1280×720 (16:9)"),
        "width": .float(1280),
        "height": .float(720),
        "shadows": .bool(true),
        "ibl": .bool(true),
        "studio_floor": .bool(true),
        "show_skybox": .bool(false),
        "show_grid": .bool(false),
        "background": .string("#0E1117FF"),
        "exposure": .float(1.0),
        "tonemapping": .string("ACES"),
        "bloom": .bool(true),
        "bloom_intensity": .float(0.25),
        "bloom_threshold": .float(1.0),
        "bloom_radius": .float(1.0),
        "fog_density": .float(0.0),
        "fog_color": .string("#7A90A8FF"),
        "fog_start": .float(4.0),
        "fog_height_falloff": .float(0.08),
        "camera": .string("Internal"),
        "camera_index": .float(0.0),
        "cam_transition": .float(0.0),
        "yaw": .float(28.0),
        "pitch": .float(18.0),
        "distance": .float(3.4),
        "fov": .float(45.0),
        "target_x": .float(0.0),
        "target_y": .float(0.0),
        "target_z": .float(0.0),
        "turntable": .bool(false),
        "turntable_speed": .float(20.0),
        "ssao": .bool(false),
        "ssao_radius": .float(0.75),
        "ssao_intensity": .float(1.0),
        "ssgi": .bool(false),
        "dof": .bool(false),
        "dof_focus": .float(3.4),
        "dof_range": .float(1.4),
        "dof_blur": .float(6.0),
        "motion_blur": .bool(false),
        "motion_shutter": .float(0.5),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var satin: SatinStageRenderer
    private var msaaRenderer: SatinStageRenderer
    private var mrtRenderer: SatinStageRenderer?
    private var wiredOutputPorts: Set<String> = []
    private var requestedAuxiliaryAOVs = false
    private var hasEncodedDepthVis = false
    private var hasEncodedNormalVis = false
    private var wiredModels: [Model3DNode] = []
    private var wiredSplats: [SplatNode] = []
    private var wiredRaymarches: [RaymarchNode] = []
    private var hasDirectWiredGeometry = false
    private var wiredGeometryHash: Int = 0
    private var proxyModel: Model3DNode?
    private var proxyGeometryRevision: UInt64 = 0
    private var hasWiredGeometry = false

    private var stageModels: [Model3DNode] = []
    private var stageSplats: [SplatNode] = []
    private var stageRaymarches: [RaymarchNode] = []
    private var sceneLights: [Light3DDescriptor] = []
    private var sceneEnvironment: Environment3DDescriptor?
    private var sceneContextHash: Int = 0
    private var wiredEnvTexture: MTLTexture?
    private var wiredEnvRevision: UInt64 = 1
    private var materialOverride: Material3DDescriptor?

    // Multi-camera support (wired `camera` port takes precedence over `camera_index` and Inspector `camera` dropdown)
    private var selectedCameraName: String = "Internal"
    private var cameraIndex: Int = 0
    private var camTransition: Double = 0.0
    private var blendedCamera: Camera3DDescriptor?
    private var isCameraTransitioning: Bool = false
    private var availableCameraNames: [String] = []
    private var wiredCamera: (name: String, descriptor: Camera3DDescriptor)?
    private var stageCameraDescriptor: Camera3DDescriptor?
    private var sceneCameras: [(name: String, descriptor: Camera3DDescriptor)] = []
    private var externalCameraAnimated: Bool = false
    private var lastActiveCameraKey: String = ""
    private var lastActiveCameraRevision: UInt64 = 0

    private var depthVisTexture: MTLTexture?
    private var normalVisTexture: MTLTexture?
    private var resolutionPreset: String = "1280×720 (16:9)"
    private var renderSize = (width: 1280, height: 720)
    private var dirty = true
    private var lastIBLReady = false
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var engineClockDelta: Double?

    // Parameters
    private var deferredMode = false
    private var shadows = true
    private var ibl = true
    private var studioFloor = true
    private var showSkybox = false
    private var showGrid = false
    private var backgroundHex = "#0E1117FF"
    private var exposure: Double = 1.0
    private var tonemappingMode: KramaTonemapMode = .aces
    private var bloom = true
    private var bloomIntensity: Double = 0.25
    private var bloomThreshold: Double = 1.0
    private var bloomRadius: Double = 1.0
    private var fogDensity: Double = 0.0
    private var fogColorHex = "#7A90A8FF"
    private var fogStart: Double = 4.0
    private var fogHeightFalloff: Double = 0.08
    private var yaw: Double = 28.0
    private var pitch: Double = 18.0
    private var distance: Double = 3.4
    private var fov: Double = 45.0
    private var targetX: Double = 0.0
    private var targetY: Double = 0.0
    private var targetZ: Double = 0.0
    private var turntable = false
    private var turntableSpeed: Double = 20.0
    private var ssao = false
    private var ssaoRadius: Double = 0.75
    private var ssaoIntensity: Double = 1.0
    private var ssgi = false
    private var dof = false
    private var dofFocus: Double = 3.4
    private var dofRange: Double = 1.4
    private var dofBlur: Double = 6.0
    private var motionBlur = false
    private var motionShutter: Double = 0.5

    private lazy var aovVisPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.aovVisMetalSource, options: nil),
              let vs = lib.makeFunction(name: "aovVisVS"),
              let fs = lib.makeFunction(name: "aovVisFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        let initialMSAA = SatinStageRenderer(context: context, sampleCount: 4, enableAOVs: false, alphaOit: false)
        self.msaaRenderer = initialMSAA
        self.satin = initialMSAA
        self.outputTexture = try? context.makeTarget(width: renderSize.width, height: renderSize.height)
        self.depthVisTexture = try? context.makeTarget(width: renderSize.width, height: renderSize.height)
        self.normalVisTexture = try? context.makeTarget(width: renderSize.width, height: renderSize.height)
        updateStatusBadge()
    }

    /// Updates the set of outgoing ports currently wired in the graph so auxiliary AOVs (`normal`, `albedo`, `emissive`)
    /// and depth/normal visualization passes are enabled only while actively wired (#3, #12).
    public func setWiredOutputPorts(_ ports: Set<String>) {
        guard ports != wiredOutputPorts else { return }
        wiredOutputPorts = ports
        let nextAux = ports.contains("normal") || ports.contains("albedo") || ports.contains("emissive")
        if nextAux != requestedAuxiliaryAOVs {
            requestedAuxiliaryAOVs = nextAux
            updateStatusBadge()
        }
        dirty = true
    }

    public var needsRender: Bool {
        dirty || turntable || externalCameraAnimated || isCameraTransitioning || (satin.isIBLReady != lastIBLReady)
            || wiredModels.contains(where: \.needsStageRender)
            || wiredSplats.contains(where: \.isStageAnimated)
            || wiredRaymarches.contains(where: \.isStageAnimated)
            || stageModels.contains(where: \.needsStageRender)
            || stageSplats.contains(where: \.isStageAnimated)
            || stageRaymarches.contains(where: \.isStageAnimated)
    }

    public var isWaitingForIBL: Bool {
        ibl && (!satin.isIBLReady || satin.isIBLInFlight)
    }

    public func syncMasterClock(delta: Double?) {
        engineClockDelta = delta
    }

    public func prewarmEnvironment() {
        let effectiveEnv: Environment3DDescriptor?
        if let wiredEnv = wiredEnvTexture {
            effectiveEnv = Environment3DDescriptor(
                preset: .customHDRI,
                exposure: sceneEnvironment?.exposure ?? 1.0,
                rotationDegrees: sceneEnvironment?.rotationDegrees ?? 0.0,
                showSkybox: showSkybox || (sceneEnvironment?.showSkybox ?? false),
                tint: sceneEnvironment?.tint ?? SIMD3(1, 1, 1),
                skyHorizonColor: sceneEnvironment?.skyHorizonColor ?? SIMD3(0.847, 0.604, 0.416),
                skyZenithColor: sceneEnvironment?.skyZenithColor ?? SIMD3(0.106, 0.208, 0.361),
                sunColor: sceneEnvironment?.sunColor ?? SIMD3(1.0, 0.878, 0.659),
                sunElevation: sceneEnvironment?.sunElevation ?? 18.0,
                sunAzimuth: sceneEnvironment?.sunAzimuth ?? 28.0,
                sunIntensity: sceneEnvironment?.sunIntensity ?? 1.2,
                equirectTexture: wiredEnv,
                textureRevision: wiredEnvRevision
            )
        } else {
            effectiveEnv = sceneEnvironment
        }
        satin.prewarmEnvironment(effectiveEnv, options: SatinStageOptions(ibl: ibl, showSkybox: showSkybox))
    }

    public func setWiredModel(_ model: Model3DNode?) {
        let nextModels = model.map { [$0] } ?? []
        setWiredGeometries(models: nextModels, splats: wiredSplats, hasWiredGeometry: !nextModels.isEmpty || !wiredSplats.isEmpty)
    }

    public func setWiredSplat(_ splat: SplatNode?) {
        let nextSplats = splat.map { [$0] } ?? []
        setWiredGeometries(models: wiredModels, splats: nextSplats, hasWiredGeometry: !wiredModels.isEmpty || !nextSplats.isEmpty)
    }

    /// Sets all live models, Gaussian splats, and Raymarch SDFs connected to this node's multi-wire `geometry` input
    /// (including flattened children of any wired `Merge3DNode`).
    public func setWiredGeometries(
        models: [Model3DNode],
        splats: [SplatNode],
        raymarches: [RaymarchNode] = [],
        hasWiredGeometry: Bool
    ) {
        var hasher = Hasher()
        hasher.combine(hasWiredGeometry)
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
        wiredModels = models
        wiredSplats = splats
        wiredRaymarches = raymarches
        hasDirectWiredGeometry = hasWiredGeometry
        if nextHash != wiredGeometryHash {
            wiredGeometryHash = nextHash
            dirty = true
        }
    }

    public func markDirty() { dirty = true }

    private func setRenderSize(width: Int, height: Int) {
        let next = (width: max(64, width), height: max(64, height))
        guard next.width != renderSize.width || next.height != renderSize.height else { return }
        renderSize = next
        outputTexture = try? context.makeTarget(width: next.width, height: next.height)
        depthVisTexture = try? context.makeTarget(width: next.width, height: next.height)
        normalVisTexture = try? context.makeTarget(width: next.width, height: next.height)
        dirty = true
    }

    public func outputTexture(forPort name: String) -> MTLTexture? {
        switch name {
        case "depth":
            return (hasEncodedDepthVis ? depthVisTexture : nil) ?? satin.aovDepthTexture ?? depthVisTexture ?? outputTexture
        case "normal":
            return (hasEncodedNormalVis ? normalVisTexture : nil) ?? satin.aovNormalTexture ?? normalVisTexture ?? outputTexture
        case "albedo":
            return satin.aovAlbedoTexture ?? outputTexture
        case "emissive":
            return satin.aovEmissiveTexture ?? outputTexture
        default:
            return outputTexture
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let nextEnv = textures["env"]
        if nextEnv !== wiredEnvTexture {
            wiredEnvTexture = nextEnv
            wiredEnvRevision &+= 1
            dirty = true
        }
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let g = geometries["geometry"] {
            hasWiredGeometry = true
            if proxyModel == nil {
                proxyModel = try? Model3DNode(id: NodeID(), scene: g.scene, context: context)
                proxyGeometryRevision = g.revision
                dirty = true
            } else if proxyGeometryRevision != g.revision {
                proxyModel?.replaceScene(g.scene)
                proxyGeometryRevision = g.revision
                dirty = true
            }
        } else if hasWiredGeometry {
            hasWiredGeometry = false
            proxyModel = nil
            proxyGeometryRevision = 0
            dirty = true
        }
    }

    public func setMaterialOverride(_ mat: Material3DDescriptor?) {
        if mat?.revision != materialOverride?.revision || (mat == nil) != (materialOverride == nil) {
            materialOverride = mat
            dirty = true
        }
    }

    public func setSceneContext(
        models: [Model3DNode],
        splats: [SplatNode] = [],
        raymarches: [RaymarchNode] = [],
        lights: [Light3DDescriptor],
        lightRevision: UInt64 = 0,
        environment: Environment3DDescriptor?,
        envRevision: UInt64 = 0
    ) {
        var hasher = Hasher()
        hasher.combine(models.count)
        for m in models {
            hasher.combine(m.id)
            hasher.combine(m.visible)
            hasher.combine(m.outputGeometryRevision)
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
        hasher.combine(lights.count)
        hasher.combine(lightRevision)
        hasher.combine(environment != nil)
        hasher.combine(envRevision)
        let nextHash = hasher.finalize()
        stageModels = models
        stageSplats = splats
        stageRaymarches = raymarches
        sceneLights = lights
        sceneEnvironment = environment
        if nextHash != sceneContextHash {
            sceneContextHash = nextHash
            dirty = true
        }
    }

    public func setCameraContext(
        wired: (name: String, descriptor: Camera3DDescriptor)?,
        available: [(name: String, descriptor: Camera3DDescriptor)],
        stageCamera: Camera3DDescriptor? = nil,
        animated: Bool = false
    ) {
        wiredCamera = wired
        sceneCameras = available
        stageCameraDescriptor = stageCamera
        externalCameraAnimated = animated
        let names = available.map(\.name)
        if names != availableCameraNames {
            availableCameraNames = names
        }
        let resolved = resolvedExternalCamera()
        let nextKey = resolved?.name ?? "Internal"
        let nextRev = resolved?.descriptor.revision ?? 0
        if nextKey != lastActiveCameraKey || nextRev != lastActiveCameraRevision || animated {
            lastActiveCameraKey = nextKey
            lastActiveCameraRevision = nextRev
            updateStatusBadge()
            dirty = true
        }
    }

    private func resolvedExternalCamera() -> (name: String, descriptor: Camera3DDescriptor)? {
        if let wiredCamera { return wiredCamera }
        if cameraIndex > 0, !sceneCameras.isEmpty {
            let idx = (cameraIndex - 1) % sceneCameras.count
            return sceneCameras[idx]
        }
        if selectedCameraName == "3D Stage", let stageCameraDescriptor {
            return ("3D Stage", stageCameraDescriptor)
        }
        guard selectedCameraName != "Internal" else { return nil }
        return sceneCameras.first { $0.name.caseInsensitiveCompare(selectedCameraName) == .orderedSame }
    }

    private func updateStatusBadge() {
        let needsMRT = ssao || ssgi || motionBlur || deferredMode || requestedAuxiliaryAOVs
        var badges: [String] = [deferredMode ? "Deferred" : (needsMRT ? "PBR MRT" : "PBR 4×")]
        if let cam = resolvedExternalCamera() {
            badges.append(cam.name)
        }
        if bloom { badges.append("Bloom") }
        if ssao { badges.append("SSAO") }
        if ssgi { badges.append("SSGI") }
        if dof { badges.append("DoF") }
        if motionBlur { badges.append("MB") }
        statusBadge = badges.joined(separator: " · ")
    }

    public var paramSpecs: [ParamSpec] {
        var camChoices: [String] = ["Internal", "3D Stage"] + availableCameraNames
        if selectedCameraName != "Internal", !camChoices.contains(selectedCameraName) {
            camChoices.append(selectedCameraName)
        }
        var specs: [ParamSpec] = [
            ParamSpec("mode", .choice(["Forward+", "Deferred"]), "Satin lighting pipeline mode (leave geometry port unwired to render ALL 3D objects in the scene together with inter-object shadows; wire geometry only to isolate a single mesh)", group: "Render"),
            ParamSpec("resolution", .choice(Self.resolutionPresets.map(\.label)), "Output render resolution & aspect ratio (16:9, 1:1 Square, 9:16 Vertical, 4:3, Cinema, or Custom)", group: "Render"),
        ]
        if resolutionPreset == "Custom" {
            specs += [
                ParamSpec("width", .number(256...4096), "Custom render width in pixels", group: "Render", step: 16),
                ParamSpec("height", .number(256...4096), "Custom render height in pixels", group: "Render", step: 16),
            ]
        }
        specs += [
            ParamSpec("shadows", .bool, "Cast real-time GPU shadow maps", group: "Render"),
            ParamSpec("ibl", .bool, "Enable studio/custom HDRI image-based lighting", group: "Render"),
            ParamSpec("studio_floor", .bool, "Render shadow-catching studio floor", group: "Render"),
            ParamSpec("show_skybox", .bool, "Render HDRI skybox dome behind scene", group: "Render"),
            ParamSpec("show_grid", .bool, "Show reference ground grid", group: "Render"),
            ParamSpec("background", .color, "Backdrop clear color (RGBA)", group: "Render"),
            ParamSpec("exposure", .number(0.1...5.0), "Scene camera exposure before tone mapping", group: "HDR & Bloom", step: 0.05),
            ParamSpec("tonemapping", .choice(KramaTonemapMode.allCases.map(\.rawValue)), "HDR highlight compression & tone-mapping curve (ACES, AgX, None)", group: "HDR & Bloom"),
            ParamSpec("bloom", .bool, "Jimenez physically-based HDR bloom before tone mapping", group: "HDR & Bloom"),
            ParamSpec("bloom_intensity", .number(0.0...2.0), "HDR bloom strength", group: "HDR & Bloom", step: 0.02),
            ParamSpec("bloom_threshold", .number(0.0...5.0), "HDR radiance threshold for bloom", group: "HDR & Bloom", step: 0.05),
            ParamSpec("bloom_radius", .number(0.25...3.0), "Bloom tent-filter spread radius", group: "HDR & Bloom", step: 0.05),
            ParamSpec("fog_density", .number(0.0...0.25), "Exponential aerial perspective haze density (0 = off)", group: "Atmosphere", step: 0.002),
            ParamSpec("fog_color", .color, "Distance fog / coastal mist color (RGBA)", group: "Atmosphere"),
            ParamSpec("fog_start", .number(0.0...50.0), "Distance where aerial fog begins (preserves foreground contrast)", group: "Atmosphere", step: 0.5),
            ParamSpec("fog_height_falloff", .number(0.0...1.0), "Vertical height decay of coastal sea-mist", group: "Atmosphere", step: 0.01),

            ParamSpec("camera", .choice(camChoices), "Active Camera 3D node (wiring a Camera 3D to the camera socket overrides this)", group: "Camera"),
            ParamSpec("camera_index", .number(0...16), "Camera switcher index (0 = use dropdown, 1..N = cut/blend to Camera 3D #N — modulatable via Sequencer / Counter / MIDI)", group: "Camera", step: 1),
            ParamSpec("cam_transition", .number(0.0...5.0), "Smooth camera transition glide time in seconds (0 = instant cut)", group: "Camera", step: 0.05),
        ]
        if resolvedExternalCamera() == nil {
            specs += [
                ParamSpec("yaw", .number(-360...360), "Camera orbit yaw (degrees)", group: "Camera", step: 0.5, unbounded: true),
                ParamSpec("pitch", .number(-89...89), "Camera orbit pitch (degrees)", group: "Camera", step: 0.5),
                ParamSpec("distance", .number(0.35...60), "Camera distance from target", group: "Camera", step: 0.05, unbounded: true),
                ParamSpec("fov", .number(15...120), "Vertical field of view (degrees)", group: "Camera", step: 0.5),
                ParamSpec("target_x", .number(-20...20), "Camera look-at X", group: "Camera", step: 0.05, unbounded: true),
                ParamSpec("target_y", .number(-20...20), "Camera look-at Y", group: "Camera", step: 0.05, unbounded: true),
                ParamSpec("target_z", .number(-20...20), "Camera look-at Z", group: "Camera", step: 0.05, unbounded: true),
                ParamSpec("turntable", .bool, "Continuously orbit camera", group: "Camera"),
                ParamSpec("turntable_speed", .number(-180...180), "Turntable orbit speed (deg/s)", group: "Camera", step: 1.0),
            ]
        }
        specs += [
            ParamSpec("ssao", .bool, "Enable XeGTAO Screen-Space Ambient Occlusion", group: "Post-FX"),
            ParamSpec("ssao_radius", .number(0.05...3.0), "SSAO sampling radius", group: "Post-FX", step: 0.05),
            ParamSpec("ssao_intensity", .number(0.0...2.0), "SSAO occlusion strength", group: "Post-FX", step: 0.05),
            ParamSpec("ssgi", .bool, "Enable Screen-Space Global Illumination bounce", group: "Post-FX"),
            ParamSpec("dof", .bool, "Enable Circular Bokeh Depth of Field", group: "Post-FX"),
            ParamSpec("dof_focus", .number(0.1...40.0), "Depth of Field focal plane distance", group: "Post-FX", step: 0.05),
            ParamSpec("dof_range", .number(0.05...20.0), "In-focus depth range", group: "Post-FX", step: 0.05),
            ParamSpec("dof_blur", .number(0.5...24.0), "Maximum Bokeh blur radius", group: "Post-FX", step: 0.25),
            ParamSpec("motion_blur", .bool, "Enable per-object velocity Motion Blur", group: "Post-FX"),
            ParamSpec("motion_shutter", .number(0.05...2.0), "Motion blur shutter angle multiplier", group: "Post-FX", step: 0.05),
        ]
        return specs
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(deferredMode ? "Deferred" : "Forward+")
        case "resolution": .string(resolutionPreset)
        case "width": .float(Double(renderSize.width))
        case "height": .float(Double(renderSize.height))
        case "shadows": .bool(shadows)
        case "ibl": .bool(ibl)
        case "studio_floor": .bool(studioFloor)
        case "show_skybox": .bool(showSkybox)
        case "show_grid": .bool(showGrid)
        case "background": .string(backgroundHex)
        case "exposure": .float(exposure)
        case "tonemapping": .string(tonemappingMode.rawValue)
        case "bloom": .bool(bloom)
        case "bloom_intensity": .float(bloomIntensity)
        case "bloom_threshold": .float(bloomThreshold)
        case "bloom_radius": .float(bloomRadius)
        case "fog_density": .float(fogDensity)
        case "fog_color": .string(fogColorHex)
        case "fog_start": .float(fogStart)
        case "fog_height_falloff": .float(fogHeightFalloff)
        case "camera": .string(wiredCamera?.name ?? selectedCameraName)
        case "camera_index": .float(Double(cameraIndex))
        case "cam_transition": .float(camTransition)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "fov": .float(fov)
        case "target_x": .float(targetX)
        case "target_y": .float(targetY)
        case "target_z": .float(targetZ)
        case "turntable": .bool(turntable)
        case "turntable_speed": .float(turntableSpeed)
        case "ssao": .bool(ssao)
        case "ssao_radius": .float(ssaoRadius)
        case "ssao_intensity": .float(ssaoIntensity)
        case "ssgi": .bool(ssgi)
        case "dof": .bool(dof)
        case "dof_focus": .float(dofFocus)
        case "dof_range": .float(dofRange)
        case "dof_blur": .float(dofBlur)
        case "motion_blur": .bool(motionBlur)
        case "motion_shutter": .float(motionShutter)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)): deferredMode = s.lowercased().hasPrefix("def")
        case ("resolution", .string(let s)):
            let low = s.lowercased()
            if let match = Self.resolutionPresets.first(where: { $0.label.caseInsensitiveCompare(s) == .orderedSame }) {
                resolutionPreset = match.label
                if match.label != "Custom" {
                    setRenderSize(width: match.width, height: match.height)
                }
            } else if low.contains("square") || low.contains("1:1") || low.contains("1080x1080") {
                resolutionPreset = "1080×1080 (1:1 Square)"
                setRenderSize(width: 1080, height: 1080)
            } else if low.contains("9:16") || low.contains("vertical") {
                resolutionPreset = "1080×1920 (9:16 Vertical)"
                setRenderSize(width: 1080, height: 1920)
            } else if low.contains("1080") {
                resolutionPreset = "1920×1080 (16:9)"
                setRenderSize(width: 1920, height: 1080)
            } else if low.contains("4:3") {
                resolutionPreset = "1440×1080 (4:3)"
                setRenderSize(width: 1440, height: 1080)
            } else if low.contains("cinema") || low.contains("2.35") {
                resolutionPreset = "1920×816 (2.35:1 Cinema)"
                setRenderSize(width: 1920, height: 816)
            } else if low.contains("custom") {
                resolutionPreset = "Custom"
            }
        case ("width", .float(let v)):
            resolutionPreset = "Custom"
            setRenderSize(width: min(max(Int(v.rounded()), 256), 4096), height: renderSize.height)
        case ("height", .float(let v)):
            resolutionPreset = "Custom"
            setRenderSize(width: renderSize.width, height: min(max(Int(v.rounded()), 256), 4096))
        case ("shadows", .bool(let b)): shadows = b
        case ("ibl", .bool(let b)): ibl = b
        case ("studio_floor", .bool(let b)): studioFloor = b
        case ("show_skybox", .bool(let b)): showSkybox = b
        case ("show_grid", .bool(let b)): showGrid = b
        case ("background", .string(let s)): if let c = RGBColor(hex: s) { backgroundHex = c.hex }
        case ("exposure", .float(let v)): exposure = min(max(v, 0.1), 5.0)
        case ("tonemapping", .string(let s)):
            tonemappingMode = KramaTonemapMode.parse(s)
        case ("bloom", .bool(let b)): bloom = b
        case ("bloom_intensity", .float(let v)): bloomIntensity = min(max(v, 0.0), 2.0)
        case ("bloom_threshold", .float(let v)): bloomThreshold = min(max(v, 0.0), 5.0)
        case ("bloom_radius", .float(let v)): bloomRadius = min(max(v, 0.25), 3.0)
        case ("fog_density", .float(let v)): fogDensity = min(max(v, 0.0), 0.25)
        case ("fog_color", .string(let s)): if let c = RGBColor(hex: s) { fogColorHex = c.hex }
        case ("fog_start", .float(let v)): fogStart = min(max(v, 0.0), 50.0)
        case ("fog_height_falloff", .float(let v)): fogHeightFalloff = min(max(v, 0.0), 1.0)
        case ("camera", .string(let s)):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            selectedCameraName = trimmed.isEmpty ? "Internal" : trimmed
        case ("camera_index", .float(let v)):
            cameraIndex = max(0, Int(v.rounded()))
        case ("cam_transition", .float(let v)):
            camTransition = min(max(v, 0.0), 5.0)
            if camTransition <= 0.01 {
                blendedCamera = nil
                isCameraTransitioning = false
            }
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = max(0.35, v)
        case ("fov", .float(let v)): fov = min(max(v, 15), 120)
        case ("target_x", .float(let v)): targetX = v
        case ("target_y", .float(let v)): targetY = v
        case ("target_z", .float(let v)): targetZ = v
        case ("turntable", .bool(let b)): turntable = b
        case ("turntable_speed", .float(let v)): turntableSpeed = v
        case ("ssao", .bool(let b)): ssao = b
        case ("ssao_radius", .float(let v)): ssaoRadius = min(max(v, 0.05), 3.0)
        case ("ssao_intensity", .float(let v)): ssaoIntensity = min(max(v, 0), 2.0)
        case ("ssgi", .bool(let b)): ssgi = b
        case ("dof", .bool(let b)): dof = b
        case ("dof_focus", .float(let v)): dofFocus = max(0.1, v)
        case ("dof_range", .float(let v)): dofRange = max(0.05, v)
        case ("dof_blur", .float(let v)): dofBlur = min(max(v, 0.5), 24.0)
        case ("motion_blur", .bool(let b)): motionBlur = b
        case ("motion_shutter", .float(let v)): motionShutter = min(max(v, 0.05), 2.0)
        default: return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        let dt: Double
        if let masterDelta = engineClockDelta {
            dt = max(0, masterDelta)
            engineClockDelta = nil
        } else {
            dt = min(max(now - lastFrameTime, 0), 0.1)
        }
        lastFrameTime = now
        if turntable {
            yaw = (yaw + turntableSpeed * dt).truncatingRemainder(dividingBy: 360)
        }
        dirty = false

        let wantsMRT = ssao || ssgi || motionBlur || deferredMode || requestedAuxiliaryAOVs
        if satin.enablesAOVs != wantsMRT {
            if wantsMRT {
                if let existingMRT = mrtRenderer {
                    satin = existingMRT
                } else {
                    let created = SatinStageRenderer(
                        context: context,
                        sampleCount: 1,
                        enableAOVs: true,
                        alphaOit: false
                    )
                    mrtRenderer = created
                    satin = created
                }
            } else {
                satin = msaaRenderer
            }
            updateStatusBadge()
        }
        lastIBLReady = satin.isIBLReady

        guard let dst = outputTexture else { return }

        var cam = Stage3DCamera()
        cam.yaw = yaw
        cam.pitch = pitch
        cam.distance = distance
        cam.fov = fov
        cam.target = SIMD3(Float(targetX), Float(targetY), Float(targetZ))

        let modelsToRender: [Model3DNode]
        let splatsToRender: [SplatNode]
        let raymarchesToRender: [RaymarchNode]
        var overriddenModels: [Model3DNode] = []
        if hasDirectWiredGeometry {
            // Preserve each wired Model3DNode's own PBR material, Material3DNode override, transform & texture maps;
            // only apply Render3DNode's `material` input to models that don't already have their own override.
            if let materialOverride {
                for m in wiredModels where m.materialOverride == nil {
                    m.materialOverride = materialOverride
                    overriddenModels.append(m)
                }
            }
            modelsToRender = wiredModels
            splatsToRender = wiredSplats
            raymarchesToRender = wiredRaymarches
        } else if let proxy = proxyModel {
            proxy.materialOverride = materialOverride
            modelsToRender = [proxy]
            splatsToRender = []
            raymarchesToRender = []
        } else {
            modelsToRender = stageModels
            splatsToRender = stageSplats
            raymarchesToRender = stageRaymarches
        }
        defer {
            for m in overriddenModels {
                m.materialOverride = nil
            }
        }

        let effectiveEnv: Environment3DDescriptor?
        if let wiredEnv = wiredEnvTexture {
            effectiveEnv = Environment3DDescriptor(
                preset: .customHDRI,
                exposure: sceneEnvironment?.exposure ?? 1.0,
                rotationDegrees: sceneEnvironment?.rotationDegrees ?? 0.0,
                showSkybox: showSkybox || (sceneEnvironment?.showSkybox ?? false),
                tint: sceneEnvironment?.tint ?? SIMD3(1, 1, 1),
                skyHorizonColor: sceneEnvironment?.skyHorizonColor ?? SIMD3(0.847, 0.604, 0.416),
                skyZenithColor: sceneEnvironment?.skyZenithColor ?? SIMD3(0.106, 0.208, 0.361),
                sunColor: sceneEnvironment?.sunColor ?? SIMD3(1.0, 0.878, 0.659),
                sunElevation: sceneEnvironment?.sunElevation ?? 18.0,
                sunAzimuth: sceneEnvironment?.sunAzimuth ?? 28.0,
                sunIntensity: sceneEnvironment?.sunIntensity ?? 1.2,
                equirectTexture: wiredEnv,
                textureRevision: wiredEnvRevision
            )
        } else {
            effectiveEnv = sceneEnvironment
        }

        let rawExternalCam = resolvedExternalCamera()?.descriptor
        let externalCam: Camera3DDescriptor?
        if let targetCam = rawExternalCam, camTransition > 0.01 {
            if var cur = blendedCamera {
                let alpha = Float(1.0 - exp(-max(dt, 1.0 / 120.0) * 5.0 / max(0.05, camTransition)))
                cur.eyePosition = cur.eyePosition + (targetCam.eyePosition - cur.eyePosition) * alpha
                cur.target = cur.target + (targetCam.target - cur.target) * alpha
                cur.fov = cur.fov + (targetCam.fov - cur.fov) * alpha
                cur.orthoScale = cur.orthoScale + (targetCam.orthoScale - cur.orthoScale) * alpha
                cur.rollDegrees = cur.rollDegrees + (targetCam.rollDegrees - cur.rollDegrees) * alpha
                cur.near = targetCam.near
                cur.far = targetCam.far
                cur.projection = targetCam.projection
                cur.autoFocus = targetCam.autoFocus
                cur.focusDistance = cur.focusDistance + (targetCam.focusDistance - cur.focusDistance) * alpha
                let err = simd_length(targetCam.eyePosition - cur.eyePosition)
                    + simd_length(targetCam.target - cur.target)
                    + abs(targetCam.fov - cur.fov) * 0.02
                if err < 0.002 {
                    blendedCamera = targetCam
                    isCameraTransitioning = false
                } else {
                    blendedCamera = cur
                    isCameraTransitioning = true
                }
                externalCam = blendedCamera
            } else {
                blendedCamera = targetCam
                isCameraTransitioning = false
                externalCam = targetCam
            }
        } else {
            blendedCamera = rawExternalCam
            isCameraTransitioning = false
            externalCam = rawExternalCam
        }
        let effectiveDoFFocus = externalCam?.resolvedFocusDistance ?? Float(dofFocus)
        let fogCol = RGBColor(hex: fogColorHex) ?? RGBColor(r: 0.48, g: 0.56, b: 0.66, a: 1)

        let opts = SatinStageOptions(
            shadows: shadows,
            ibl: ibl,
            studioFloor: studioFloor,
            showSkybox: showSkybox,
            exposure: Float(exposure),
            tonemapMode: tonemappingMode,
            bloom: bloom,
            bloomIntensity: Float(bloomIntensity),
            bloomThreshold: Float(bloomThreshold),
            bloomRadius: Float(bloomRadius),
            fogDensity: Float(fogDensity),
            fogColor: SIMD3(Float(fogCol.r), Float(fogCol.g), Float(fogCol.b)),
            fogStart: Float(fogStart),
            fogHeightFalloff: Float(fogHeightFalloff),
            ssao: ssao,
            ssaoRadius: Float(ssaoRadius),
            ssaoIntensity: Float(ssaoIntensity),
            ssgi: ssgi,
            dof: dof,
            dofFocusDistance: effectiveDoFFocus,
            dofFocusRange: Float(dofRange),
            dofMaxBlur: Float(dofBlur),
            motionBlur: motionBlur,
            motionBlurShutter: Float(motionShutter),
            deferred: deferredMode,
            oit: false
        )

        // Sync active tone-mapping, exposure & bloom into shared preview options so 3D node tiles match (#8).
        context.previewStageOptions = SatinStageOptions(
            shadows: true,
            ibl: true,
            studioFloor: false,
            showSkybox: false,
            exposure: Float(exposure),
            tonemapMode: tonemappingMode,
            bloom: bloom,
            bloomIntensity: Float(bloomIntensity),
            bloomThreshold: Float(bloomThreshold),
            bloomRadius: Float(bloomRadius)
        )

        satin.render(
            models: modelsToRender,
            splats: splatsToRender,
            raymarches: raymarchesToRender,
            lights: sceneLights,
            environment: effectiveEnv,
            camera: cam,
            cameraOverride: externalCam,
            renderPass: "lit",
            showGrid: showGrid,
            showAxes: false,
            backgroundHex: backgroundHex,
            options: opts,
            fourView: false,
            into: dst,
            on: commandBuffer
        )

        // Visualize reverse-Z depth & world normals into standard .bgra8Unorm textures only when wired (#12).
        hasEncodedDepthVis = false
        hasEncodedNormalVis = false
        if let pso = aovVisPipeline {
            if wiredOutputPorts.contains("depth"), let rawDepth = satin.aovDepthTexture, let depthDst = depthVisTexture {
                encodeAOVVis(source: rawDepth, into: depthDst, mode: 0, pipeline: pso, on: commandBuffer)
                hasEncodedDepthVis = true
            }
            if wiredOutputPorts.contains("normal"), let rawNormal = satin.aovNormalTexture, let normDst = normalVisTexture {
                encodeAOVVis(source: rawNormal, into: normDst, mode: 1, pipeline: pso, on: commandBuffer)
                hasEncodedNormalVis = true
            }
        }
    }

    private func encodeAOVVis(source: MTLTexture, into dst: MTLTexture, mode: Int32, pipeline: MTLRenderPipelineState, on commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var m = mode
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentBytes(&m, length: MemoryLayout<Int32>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let aovVisMetalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V aovVisVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o;
    }
    fragment float4 aovVisFS(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant int& mode [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::nearest);
        float4 v = src.sample(s, in.uv);
        if (mode == 0) {
            // Reverse-Z depth -> linear near-bright grayscale
            float z = clamp(pow(v.r, 0.35), 0.0, 1.0);
            return float4(z, z, z, 1.0);
        } else {
            // View/world normal (-1..1) -> (0..1) RGB
            float3 n = clamp(v.rgb * 0.5 + 0.5, 0.0, 1.0);
            return float4(n, 1.0);
        }
    }
    """
}
