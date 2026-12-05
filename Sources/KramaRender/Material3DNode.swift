import Foundation
import KramaCore
import Metal
import QuartzCore
import Satin
import simd

/// Full Satin `PhysicalMaterial` descriptor shared between `Material3DNode`, `Model3DNode`,
/// `SatinStageRenderer`, and `Render3DNode`.
public struct Material3DDescriptor: @unchecked Sendable {
    public var baseColor: SIMD4<Float>
    public var metallic: Float
    public var roughness: Float
    public var specular: Float
    public var occlusion: Float
    public var emissiveColor: SIMD3<Float>
    public var emissiveStrength: Float
    public var clearcoat: Float
    public var clearcoatRoughness: Float
    public var transmission: Float
    public var ior: Float
    public var thickness: Float
    public var subsurface: Float
    public var sheen: Float
    public var anisotropic: Float
    public var doubleSided: Bool
    public var wireframe: Bool
    public var maps: [String: MTLTexture]
    public var revision: UInt64
}

/// Spatial **Material PBR** node exposing Satin's full `PhysicalMaterial` (clearcoat, transmission/glass,
/// IOR, subsurface, sheen, anisotropy, metallic/roughness, emissive, and 6 texture map slots) with a
/// live GPU Satin PBR material preview sphere.
@MainActor
public final class Material3DNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["baseColor", "normal", "roughness", "metallic", "emissive", "ao"]

    public static let defaultParams: [String: ParamValue] = [
        "base_color": .string("#E8ECF2FF"),
        "metallic": .float(0.15),
        "roughness": .float(0.28),
        "specular": .float(0.5),
        "occlusion": .float(1.0),
        "emissive_color": .string("#000000FF"),
        "emissive_strength": .float(0.0),
        "clearcoat": .float(0.0),
        "clearcoat_roughness": .float(0.1),
        "transmission": .float(0.0),
        "ior": .float(1.5),
        "thickness": .float(0.5),
        "subsurface": .float(0.0),
        "sheen": .float(0.0),
        "anisotropic": .float(0.0),
        "double_sided": .bool(false),
        "wireframe": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var materialRevision: UInt64 = 1

    private let context: RenderContext
    private var dirty = true
    private var maps: [String: MTLTexture] = [:]

    // Material parameters
    private var baseColorHex: String = "#E8ECF2FF"
    private var metallic: Double = 0.15
    private var roughness: Double = 0.28
    private var specular: Double = 0.5
    private var occlusion: Double = 1.0
    private var emissiveHex: String = "#000000FF"
    private var emissiveStrength: Double = 0.0
    private var clearcoat: Double = 0.0
    private var clearcoatRoughness: Double = 0.1
    private var transmission: Double = 0.0
    private var ior: Double = 1.5
    private var thickness: Double = 0.5
    private var subsurface: Double = 0.0
    private var sheen: Double = 0.0
    private var anisotropic: Double = 0.0
    private var doubleSided: Bool = false
    private var wireframe: Bool = false

    // Live Satin GPU preview sphere
    private var satinContext: Satin.Context?
    private var previewEncoder: Satin.RenderEncoder?
    private var previewScene: IBLScene?
    private var previewCamera: PerspectiveCamera?
    private var previewSphere: Satin.Mesh?
    private var previewMaterial: PhysicalMaterial?
    private var frameTime: FrameTime = .first()
    private var iblReady = false

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 512, height: 512)
        self.statusBadge = "Physical PBR"
    }

    public var needsRender: Bool { dirty }

    public func markDirty() { dirty = true }

    public var descriptor: Material3DDescriptor {
        let base = RGBColor(hex: baseColorHex) ?? RGBColor(r: 0.91, g: 0.92, b: 0.95, a: 1)
        let em = RGBColor(hex: emissiveHex) ?? RGBColor(r: 0, g: 0, b: 0, a: 1)
        return Material3DDescriptor(
            baseColor: SIMD4(Float(base.r), Float(base.g), Float(base.b), Float(base.a)),
            metallic: Float(metallic),
            roughness: Float(max(0.04, roughness)),
            specular: Float(specular),
            occlusion: Float(occlusion),
            emissiveColor: SIMD3(Float(em.r), Float(em.g), Float(em.b)),
            emissiveStrength: Float(emissiveStrength),
            clearcoat: Float(clearcoat),
            clearcoatRoughness: Float(clearcoatRoughness),
            transmission: Float(transmission),
            ior: Float(ior),
            thickness: Float(thickness),
            subsurface: Float(subsurface),
            sheen: Float(sheen),
            anisotropic: Float(anisotropic),
            doubleSided: doubleSided,
            wireframe: wireframe,
            maps: maps,
            revision: materialRevision
        )
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != maps.count || textures.contains(where: { maps[$0.key] !== $0.value }) else { return }
        maps = textures
        materialRevision &+= 1
        dirty = true
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("base_color", .color, "Base albedo color (RGBA)", group: "PBR Base"),
            ParamSpec("metallic", .number(0...1), "Metallic factor (0 dielectric to 1 metal)", group: "PBR Base", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness (0.04 mirror to 1 matte)", group: "PBR Base", step: 0.01),
            ParamSpec("specular", .number(0...1), "Dielectric specular reflectance", group: "PBR Base", step: 0.01),
            ParamSpec("occlusion", .number(0...1), "Ambient occlusion strength", group: "PBR Base", step: 0.01),
            ParamSpec("emissive_color", .color, "Self-illuminated emissive color", group: "Emissive"),
            ParamSpec("emissive_strength", .number(0...10), "Emissive HDR multiplier", group: "Emissive", step: 0.05),
            ParamSpec("clearcoat", .number(0...1), "Clearcoat lacquer layer strength", group: "Physical"),
            ParamSpec("clearcoat_roughness", .number(0...1), "Clearcoat layer roughness", group: "Physical"),
            ParamSpec("transmission", .number(0...1), "Glass / dielectric transmission", group: "Physical"),
            ParamSpec("ior", .number(1.0...2.5), "Index of refraction (1.5 glass, 1.33 water)", group: "Physical", step: 0.01),
            ParamSpec("thickness", .number(0...5), "Volume thickness for transmission/subsurface", group: "Physical", step: 0.05),
            ParamSpec("subsurface", .number(0...1), "Subsurface scattering amount", group: "Physical"),
            ParamSpec("sheen", .number(0...1), "Velvet / cloth grazing sheen", group: "Physical"),
            ParamSpec("anisotropic", .number(0...1), "Brushed metal anisotropy", group: "Physical"),
            ParamSpec("double_sided", .bool, "Render both front and back faces", group: "Display"),
            ParamSpec("wireframe", .bool, "Render mesh as wireframe", group: "Display"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "base_color": .string(baseColorHex)
        case "metallic": .float(metallic)
        case "roughness": .float(roughness)
        case "specular": .float(specular)
        case "occlusion": .float(occlusion)
        case "emissive_color": .string(emissiveHex)
        case "emissive_strength": .float(emissiveStrength)
        case "clearcoat": .float(clearcoat)
        case "clearcoat_roughness": .float(clearcoatRoughness)
        case "transmission": .float(transmission)
        case "ior": .float(ior)
        case "thickness": .float(thickness)
        case "subsurface": .float(subsurface)
        case "sheen": .float(sheen)
        case "anisotropic": .float(anisotropic)
        case "double_sided": .bool(doubleSided)
        case "wireframe": .bool(wireframe)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("base_color", .string(let s)): if let c = RGBColor(hex: s) { baseColorHex = c.hex }
        case ("metallic", .float(let v)): metallic = min(max(v, 0), 1)
        case ("roughness", .float(let v)): roughness = min(max(v, 0.04), 1)
        case ("specular", .float(let v)): specular = min(max(v, 0), 1)
        case ("occlusion", .float(let v)): occlusion = min(max(v, 0), 1)
        case ("emissive_color", .string(let s)): if let c = RGBColor(hex: s) { emissiveHex = c.hex }
        case ("emissive_strength", .float(let v)): emissiveStrength = max(0, v)
        case ("clearcoat", .float(let v)): clearcoat = min(max(v, 0), 1)
        case ("clearcoat_roughness", .float(let v)): clearcoatRoughness = min(max(v, 0), 1)
        case ("transmission", .float(let v)): transmission = min(max(v, 0), 1)
        case ("ior", .float(let v)): ior = min(max(v, 1.0), 2.5)
        case ("thickness", .float(let v)): thickness = max(0, v)
        case ("subsurface", .float(let v)): subsurface = min(max(v, 0), 1)
        case ("sheen", .float(let v)): sheen = min(max(v, 0), 1)
        case ("anisotropic", .float(let v)): anisotropic = min(max(v, 0), 1)
        case ("double_sided", .bool(let b)): doubleSided = b
        case ("wireframe", .bool(let b)): wireframe = b
        default: return
        }
        materialRevision &+= 1
        dirty = true
    }

    private func ensurePreviewPipeline() {
        guard satinContext == nil else { return }
        let samples = context.device.supportsTextureSampleCount(4) ? 4 : 1
        let sc = Satin.Context(
            device: context.device,
            sampleCount: samples,
            colorPixelFormat: RenderContext.pixelFormat,
            depthPixelFormat: .depth32Float
        )
        let enc = Satin.RenderEncoder(
            label: "Material3D Preview",
            context: sc,
            clearColor: simd_float4(0.06, 0.07, 0.09, 1.0),
            clearDepth: 0.0,
            frameBufferOnly: false
        )
        enc.colorMultisampleTextureStorageMode = .private
        enc.depthMultisampleTextureStorageMode = .private
        enc.colorStoreAction = .store
        enc.depthTextureStorageMode = .private
        let scene = IBLScene(context: sc, label: "MatPreviewScene")
        let key = DirectionalLight(context: sc, label: "Key", color: simd_float3(1, 0.97, 0.93), intensity: 2.6)
        key.position = simd_float3(3.5, 4.5, 4.5)
        key.lookAt(target: .zero)
        let fill = DirectionalLight(context: sc, label: "Fill", color: simd_float3(0.7, 0.85, 1.0), intensity: 1.0)
        fill.position = simd_float3(-4.0, 2.0, -2.5)
        fill.lookAt(target: .zero)
        scene.add(key)
        scene.add(fill)

        let mat = PhysicalMaterial(context: sc)
        mat.tonemapping = .aces
        mat.gammaCorrection = 1.0
        let geo = IcoSphereGeometry(context: sc, radius: 0.95, resolution: 4)
        let sphere = Satin.Mesh(context: sc, label: "MatSphere", geometry: geo, material: mat)
        scene.add(sphere)

        let cam = PerspectiveCamera(context: sc, position: simd_float3(0, 0.25, 2.9), near: 0.05, far: 20, fov: 42)
        cam.lookAt(target: .zero)

        if let hdri = Environment3DNode.makeProceduralHDRI(preset: .studioSoftbox, device: context.device) {
            let cb = Self.makeIBLCallback { [weak self] in
                Task { @MainActor [weak self] in
                    self?.iblReady = true
                    self?.dirty = true
                }
            }
            scene.setEnvironment(texture: hdri, cubemapSize: 128, reflectionSize: 128, irradianceSize: 32, completion: cb)
        }

        satinContext = sc
        previewEncoder = enc
        previewScene = scene
        previewCamera = cam
        previewSphere = sphere
        previewMaterial = mat
    }

    nonisolated private static func makeIBLCallback(_ onReady: @escaping @Sendable () -> Void) -> (Result<Void, Error>) -> Void {
        { result in if case .success = result { onReady() } }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard dirty else { return }
        dirty = false
        ensurePreviewPipeline()
        guard let dst = outputTexture,
              let enc = previewEncoder,
              let scene = previewScene,
              let cam = previewCamera,
              let sphere = previewSphere,
              let pbr = previewMaterial else { return }

        let d = descriptor
        Self.apply(descriptor: d, to: pbr, iblIntensity: iblReady ? 1.0 : 0.0)
        sphere.cullMode = d.doubleSided ? .none : .back
        sphere.triangleFillMode = d.wireframe ? .lines : .fill
        scene.environmentIntensity = iblReady ? 1.0 : 0.0

        let now = CACurrentMediaTime()
        frameTime = frameTime.next(time: now, hostMediaTime: now)
        enc.size = (Float(dst.width), Float(dst.height))
        cam.aspect = Float(dst.width) / Float(max(1, dst.height))
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dst
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.06, 0.07, 0.09, 1.0)
        let vp = MTLViewport(originX: 0, originY: 0, width: Double(dst.width), height: Double(dst.height), znear: 0, zfar: 1)
        try? enc.draw(frame: frameTime, renderPassDescriptor: rpd, commandBuffer: commandBuffer, scene: scene, camera: cam, viewport: vp, renderTarget: dst)
    }

    /// Applies a `Material3DDescriptor` onto any Satin `PhysicalMaterial`.
    public static func apply(descriptor d: Material3DDescriptor, to pbr: PhysicalMaterial, iblIntensity: Float) {
        // Bind textures first: Satin's `StandardMaterial.setTexture` resets scalar/color factors to 1.0
        // whenever a texture reference changes, so numeric parameters must be written after `setTexture`.
        pbr.setTexture(d.maps["baseColor"].map { RenderContext.srgbTextureView(for: $0) }, type: .baseColor)
        pbr.setTexture(d.maps["normal"], type: .normal)
        pbr.setTexture(d.maps["roughness"], type: .roughness)
        pbr.setTexture(d.maps["metallic"], type: .metallic)
        pbr.setTexture(d.maps["emissive"].map { RenderContext.srgbTextureView(for: $0) }, type: .emissive)
        pbr.setTexture(d.maps["ao"], type: .occlusion)

        pbr.baseColor = RenderContext.srgbToLinear4(d.baseColor)
        pbr.metallic = d.metallic
        pbr.roughness = d.roughness
        pbr.specular = d.specular
        pbr.occlusion = d.occlusion
        let emLinear = RenderContext.srgbToLinear3(d.emissiveColor) * d.emissiveStrength
        pbr.emissiveColor = simd_float4(emLinear, 1.0)
        pbr.clearcoat = d.clearcoat
        pbr.clearcoatRoughness = d.clearcoatRoughness
        pbr.transmission = d.transmission
        pbr.ior = d.ior
        pbr.thickness = d.thickness
        pbr.subsurface = d.subsurface
        pbr.sheen = d.sheen
        pbr.anisotropic = d.anisotropic
        pbr.environmentIntensity = iblIntensity
    }
}
