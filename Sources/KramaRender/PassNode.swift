import Foundation
import KramaCore
import Metal
import simd

/// Phase 9 Step 6 AOV / inspection pass node (`PassNode`) generating live `Depth`, `Normal`,
/// `Edge` (Sobel depth+normal contour matte), `Cryptomatte / ID`, `Albedo`, `Roughness`, and
/// `Metallic` textures from wired 3D geometry (or the shared 3D Stage scene).
@MainActor
public final class PassNode: CanvasNode, GeometryInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["geometry"]

    public enum PassKind: String, CaseIterable, Sendable {
        case depth = "Depth"
        case normal = "Normal"
        case edge = "Edge"
        case id = "Cryptomatte / ID"
        case albedo = "Albedo"
        case roughness = "Roughness"
        case metallic = "Metallic"
    }

    public static let defaultParams: [String: ParamValue] = [
        "pass": .string(PassKind.depth.rawValue),
        "near_clip": .float(0.1),
        "far_clip": .float(12.0),
        "edge_threshold": .float(0.18),
        "invert": .bool(false),
        "yaw": .float(25.0),
        "pitch": .float(18.0),
        "distance": .float(3.0),
        "fov": .float(45.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var needsRender = true

    private let context: RenderContext
    private var passKind: PassKind = .depth
    private var nearClip: Double = 0.1
    private var farClip: Double = 12.0
    private var edgeThreshold: Double = 0.18
    private var invert: Bool = false
    private var yaw: Double = 25.0
    private var pitch: Double = 18.0
    private var distance: Double = 3.0
    private var fov: Double = 45.0

    private var stageModels: [Model3DNode] = []
    private var fallbackModel: Model3DNode?
    private var wiredGeoRevision: UInt64 = 0
    private var width = 768
    private var height = 512

    private var intermediateColor: MTLTexture?
    private var intermediateDepth: MTLTexture?
    private var idColorTex: MTLTexture?
    private var depthState: MTLDepthStencilState?
    private lazy var satinRenderer: SatinStageRenderer = SatinStageRenderer(
        context: context,
        sampleCount: 4,
        enableAOVs: false
    )

    private struct PassUniforms {
        var mode: Int32         // 0=passthrough, 1=edge, 2=depthRemap
        var invert: Int32
        var edgeThreshold: Float
        var nearClip: Float
        var farClip: Float
        var texelX: Float
        var texelY: Float
        var pad0: Float = 0
    }

    private struct IDUniforms {
        var viewProj: simd_float4x4
        var modelMatrix: simd_float4x4
        var idColor: SIMD4<Float>
    }

    private lazy var postPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "passVS"),
              let fs = lib.makeFunction(name: "passPostFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var idPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "passIDVS"),
              let fs = lib.makeFunction(name: "passIDFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        d.depthAttachmentPixelFormat = .depth32Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .lessEqual
        dd.isDepthWriteEnabled = true
        self.depthState = context.device.makeDepthStencilState(descriptor: dd)
        self.fallbackModel = try? Shape3DNode(id: NodeID(), context: context)
        self.outputTexture = try? context.makeTarget(width: width, height: height)
        self.statusBadge = passKind.rawValue
    }

    public func setStageModels(_ models: [Model3DNode]) {
        stageModels = models
        needsRender = true
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let src = geometries["geometry"] {
            if src.revision != wiredGeoRevision {
                wiredGeoRevision = src.revision
                fallbackModel?.replaceScene(src.scene)
                needsRender = true
            }
        } else if wiredGeoRevision != 0 {
            wiredGeoRevision = 0
            fallbackModel?.replaceScene(ProceduralMeshBuilder.build(ProceduralMeshBuilder.Spec()))
            needsRender = true
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("pass", .choice(PassKind.allCases.map(\.rawValue)),
                      "AOV render pass: Depth, Normal, Edge, Cryptomatte / ID, Albedo, Roughness, or Metallic", group: "Pass"),
            ParamSpec("near_clip", .number(0.01...20.0), "Near depth clip plane", group: "Pass", step: 0.05),
            ParamSpec("far_clip", .number(1.0...200.0), "Far depth clip plane", group: "Pass", step: 0.25),
            ParamSpec("edge_threshold", .number(0.01...1.0), "Sobel contour sensitivity in Edge pass", group: "Pass", step: 0.01),
            ParamSpec("invert", .bool, "Invert output pass matte", group: "Pass"),
            ParamSpec("yaw", .number(-180...180), "Camera orbit yaw (degrees)", group: "Camera", step: 1, unbounded: true),
            ParamSpec("pitch", .number(-89...89), "Camera orbit pitch (degrees)", group: "Camera", step: 1),
            ParamSpec("distance", .number(0.5...25.0), "Camera distance", group: "Camera", step: 0.1),
            ParamSpec("fov", .number(20...100), "Camera vertical FOV", group: "Camera", step: 1),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "pass": .string(passKind.rawValue)
        case "near_clip": .float(nearClip)
        case "far_clip": .float(farClip)
        case "edge_threshold": .float(edgeThreshold)
        case "invert": .bool(invert)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "fov": .float(fov)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("pass", .string(let s)):
            if let k = PassKind.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                passKind = k
            } else {
                switch s.lowercased() {
                case "id", "cryptomatte", "matte": passKind = .id
                case "normals", "normal": passKind = .normal
                case "edge", "edges", "contour": passKind = .edge
                case "depth": passKind = .depth
                case "albedo": passKind = .albedo
                case "roughness": passKind = .roughness
                case "metallic": passKind = .metallic
                default: return
                }
            }
            statusBadge = passKind.rawValue
        case ("near_clip", .float(let v)): nearClip = min(max(v, 0.01), 20.0)
        case ("far_clip", .float(let v)): farClip = min(max(v, 1.0), 200.0)
        case ("edge_threshold", .float(let v)): edgeThreshold = min(max(v, 0.01), 1.0)
        case ("invert", .bool(let b)): invert = b
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = min(max(v, 0.5), 25.0)
        case ("fov", .float(let v)): fov = min(max(v, 20), 100)
        default: return
        }
        needsRender = true
    }

    private func ensureTargets() -> (out: MTLTexture, inter: MTLTexture, depth: MTLTexture)? {
        if outputTexture == nil || outputTexture?.width != width || outputTexture?.height != height {
            outputTexture = try? context.makeTarget(width: width, height: height)
        }
        if intermediateColor == nil || intermediateColor?.width != width || intermediateColor?.height != height {
            intermediateColor = try? context.makeTarget(width: width, height: height)
        }
        if intermediateDepth == nil || intermediateDepth?.width != width || intermediateDepth?.height != height {
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
            dd.usage = [.renderTarget]
            dd.storageMode = .private
            intermediateDepth = context.device.makeTexture(descriptor: dd)
        }
        guard let out = outputTexture, let inter = intermediateColor, let depth = intermediateDepth else { return nil }
        return (out, inter, depth)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        needsRender = false
        let models: [Model3DNode]
        if wiredGeoRevision != 0, let fm = fallbackModel {
            models = [fm]
        } else if !stageModels.isEmpty {
            models = stageModels
        } else if let fm = fallbackModel {
            models = [fm]
        } else {
            return
        }
        var cam = Stage3DCamera()
        cam.yaw = yaw; cam.pitch = pitch; cam.distance = distance; cam.fov = fov
        renderPass(passKind, models: models, camera: cam, on: commandBuffer)
    }

    /// Renders a specific AOV pass for `models` using `camera` into `outputTexture` (also powers `canvas.capture_passes`).
    public func renderPass(_ kind: PassKind, models: [Model3DNode], camera: Stage3DCamera, on commandBuffer: MTLCommandBuffer) {
        guard let targets = ensureTargets(), let depthState, let postPSO = postPipeline else { return }

        let aspect = Float(width) / Float(max(1, height))
        let nearZ = Float(min(nearClip, farClip - 0.05))
        let farZ = Float(max(farClip, nearClip + 0.1))
        let viewProj = camera.viewProjection(aspect: aspect, nearZ: nearZ, farZ: farZ)
        let eye = camera.eyePosition()

        // 1. Render base geometry pass into intermediateColor (Satin 4× MSAA for AOVs, ID pipeline for Cryptomatte)
        if kind == .id {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = targets.inter
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rp.colorAttachments[0].storeAction = .store
            rp.depthAttachment.texture = targets.depth
            rp.depthAttachment.loadAction = .clear
            rp.depthAttachment.storeAction = .dontCare
            rp.depthAttachment.clearDepth = 1.0
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp), let idPSO = idPipeline {
                enc.setDepthStencilState(depthState)
                enc.setRenderPipelineState(idPSO)
                for (idx, model) in models.enumerated() {
                    let col = Self.cryptomatteColor(for: idx + 1)
                    model.encodeForPicking(into: enc, viewProj: viewProj, idColor: col)
                }
                enc.endEncoding()
            }
        } else {
            let modelPass: String = switch kind {
            case .depth: "depth_matte"
            case .normal, .edge: "normals"
            case .albedo: "albedo"
            case .roughness: "roughness"
            case .metallic: "metallic"
            case .id: "lit"
            }
            let camDesc = Camera3DDescriptor(
                id: id,
                mode: .orbit,
                projection: .perspective,
                eyePosition: eye,
                target: camera.target,
                fov: Float(camera.fov),
                orthoScale: 4.0,
                near: nearZ,
                far: farZ,
                rollDegrees: 0,
                autoFocus: false,
                focusDistance: Float(camera.distance),
                revision: 1
            )
            satinRenderer.render(
                models: models,
                camera: camera,
                cameraOverride: camDesc,
                renderPass: modelPass,
                showGrid: false,
                showAxes: false,
                backgroundHex: "#00000000",
                options: SatinStageOptions(
                    shadows: false,
                    ibl: false,
                    studioFloor: false,
                    showSkybox: false,
                    tonemapMode: .none,
                    bloom: false
                ),
                fourView: false,
                into: targets.inter,
                on: commandBuffer
            )
        }

        // 2. Post-process pass (Sobel Edge / Invert / Clean matte copy)
        let postRP = MTLRenderPassDescriptor()
        postRP.colorAttachments[0].texture = targets.out
        postRP.colorAttachments[0].loadAction = .clear
        postRP.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        postRP.colorAttachments[0].storeAction = .store
        guard let enc2 = commandBuffer.makeRenderCommandEncoder(descriptor: postRP) else { return }
        var u = PassUniforms(
            mode: kind == .edge ? 1 : 0,
            invert: invert ? 1 : 0,
            edgeThreshold: Float(edgeThreshold),
            nearClip: nearZ,
            farClip: farZ,
            texelX: 1.0 / Float(width),
            texelY: 1.0 / Float(height)
        )
        enc2.setRenderPipelineState(postPSO)
        enc2.setFragmentTexture(targets.inter, index: 0)
        enc2.setFragmentBytes(&u, length: MemoryLayout<PassUniforms>.stride, index: 0)
        enc2.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc2.endEncoding()
    }

    /// Captures Depth, Normal, Edge, and Cryptomatte/ID PNG files to `directory` for `canvas.capture_passes`.
    public static func captureAllPasses(
        context: RenderContext,
        models: [Model3DNode],
        camera: Stage3DCamera,
        directory: URL
    ) throws -> [String: String] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let node = PassNode(id: NodeID(), context: context)
        let passList: [(key: String, kind: PassKind)] = [
            ("depth", .depth),
            ("normal", .normal),
            ("edge", .edge),
            ("id", .id),
        ]
        var paths: [String: String] = [:]
        for item in passList {
            guard let cb = context.queue.makeCommandBuffer() else {
                throw RenderError(description: "failed to allocate Metal command buffer for pass capture")
            }
            node.renderPass(item.kind, models: models, camera: camera, on: cb)
            cb.commit()
            cb.waitUntilCompleted()
            guard let tex = node.outputTexture else { continue }
            let url = directory.appendingPathComponent("pass_\(item.key).png")
            try writePNG(tex, to: url)
            paths[item.key] = url.path
        }
        return paths
    }

    private static func cryptomatteColor(for index: Int) -> SIMD4<Float> {
        // Golden-ratio hue stepping produces maximally distinct object-ID matte colors
        let hue = Float(index) * 0.61803398875
        let h = (hue - floor(hue)) * 6.0
        let x = 1.0 - abs(fmod(h, 2.0) - 1.0)
        let rgb: SIMD3<Float> = switch Int(h) % 6 {
        case 0: SIMD3(1, x, 0.15)
        case 1: SIMD3(x, 1, 0.15)
        case 2: SIMD3(0.15, 1, x)
        case 3: SIMD3(0.15, x, 1)
        case 4: SIMD3(x, 0.15, 1)
        default: SIMD3(1, 0.15, x)
        }
        return SIMD4(rgb.x, rgb.y, rgb.z, 1.0)
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct PassV {
        float4 position [[position]];
        float2 uv;
    };

    struct PassUniforms {
        int mode;
        int invert;
        float edgeThreshold;
        float nearClip;
        float farClip;
        float texelX;
        float texelY;
        float pad0;
    };

    vertex PassV passVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        PassV o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    fragment float4 passPostFS(PassV in [[stage_in]], texture2d<float> src [[texture(0)]], constant PassUniforms& u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 col = src.sample(s, in.uv);
        if (u.mode == 1) {
            // Sobel edge detector across normal/silhouette discontinuities
            float2 d = float2(u.texelX, u.texelY);
            float4 tl = src.sample(s, in.uv + float2(-d.x, -d.y));
            float4 t  = src.sample(s, in.uv + float2( 0.0, -d.y));
            float4 tr = src.sample(s, in.uv + float2( d.x, -d.y));
            float4 l  = src.sample(s, in.uv + float2(-d.x,  0.0));
            float4 r  = src.sample(s, in.uv + float2( d.x,  0.0));
            float4 bl = src.sample(s, in.uv + float2(-d.x,  d.y));
            float4 b  = src.sample(s, in.uv + float2( 0.0,  d.y));
            float4 br = src.sample(s, in.uv + float2( d.x,  d.y));
            float4 gx = -tl - 2.0 * l - bl + tr + 2.0 * r + br;
            float4 gy = -tl - 2.0 * t - tr + bl + 2.0 * b + br;
            float mag = length(gx.rgb) + length(gy.rgb) + abs(gx.a) + abs(gy.a);
            float edge = smoothstep(u.edgeThreshold * 0.5, u.edgeThreshold * 1.5, mag);
            col = float4(float3(edge), 1.0);
        }
        if (u.invert != 0) {
            col.rgb = 1.0 - col.rgb;
        }
        return float4(col.rgb, 1.0);
    }

    struct PassIDVert {
        float4 position;
        float4 normal;
        float2 uv;
        float2 pad;
        float4 color;
    };

    struct PassIDInst {
        float4x4 transform;
        float4 tintAndScale;
        float4 mapUV;
    };

    struct PassIDUniforms {
        float4x4 viewProj;
        float4x4 modelMatrix;
        float4 idColor;
    };

    struct PassIDOut {
        float4 position [[position]];
    };

    vertex PassIDOut passIDVS(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device PassIDVert* verts [[buffer(0)]],
        constant PassIDUniforms& u [[buffer(1)]],
        const device PassIDInst* instances [[buffer(2)]]
    ) {
        PassIDOut o;
        float3 localP = verts[vid].position.xyz * instances[iid].tintAndScale.w;
        float4 world = u.modelMatrix * (instances[iid].transform * float4(localP, 1.0));
        o.position = u.viewProj * world;
        return o;
    }

    fragment float4 passIDFS(constant PassIDUniforms& u [[buffer(0)]]) {
        return u.idColor;
    }
    """
}
