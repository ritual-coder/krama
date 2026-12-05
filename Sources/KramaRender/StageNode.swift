import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Phase 9 Step 8 3D Venue & Virtual Projectors node (`StageNode`) in the Patchbay **Spatial**
/// category. Renders a 3D architectural stage venue (custom wired `.geometry` or built-in
/// proscenium stage + cyclorama + scenic towers) with up to 2 live GPU projective-texture-mapped
/// virtual projectors fed by `OutputNode`s or any texture node.
@MainActor
public final class StageNode: CanvasNode, TextureInputNode, GeometryInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["venue"]
    public static let textureInputPortNames: [String] = ["proj1", "proj2"]

    public static let defaultParams: [String: ParamValue] = [
        "proj1_enabled": .bool(true),
        "proj1_x": .float(0.0),
        "proj1_y": .float(1.4),
        "proj1_z": .float(3.4),
        "proj1_target_x": .float(0.0),
        "proj1_target_y": .float(0.6),
        "proj1_target_z": .float(-1.5),
        "proj1_fov": .float(42.0),
        "proj1_intensity": .float(1.6),

        "proj2_enabled": .bool(false),
        "proj2_x": .float(2.4),
        "proj2_y": .float(1.6),
        "proj2_z": .float(2.6),
        "proj2_target_x": .float(-0.4),
        "proj2_target_y": .float(0.5),
        "proj2_target_z": .float(-1.2),
        "proj2_fov": .float(38.0),
        "proj2_intensity": .float(1.4),

        "ambient": .float(0.18),
        "show_frustums": .bool(true),
        "yaw": .float(24.0),
        "pitch": .float(18.0),
        "distance": .float(5.2),
        "fov": .float(48.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var venueScene: ModelSceneData
    private var venueRevision: UInt64 = 0
    private var vertexBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var depthTarget: MTLTexture?
    private var depthState: MTLDepthStencilState?
    private var fallbackCheckerTex: MTLTexture?
    private var fallbackBlackTex: MTLTexture?

    private var inputs: [String: MTLTexture] = [:]
    private var dirty = true
    private let width = 960
    private let height = 540

    private var proj1Enabled = true
    private var proj1Pos = SIMD3<Float>(0, 1.4, 3.4)
    private var proj1Target = SIMD3<Float>(0, 0.6, -1.5)
    private var proj1Fov: Double = 42.0
    private var proj1Intensity: Double = 1.6

    private var proj2Enabled = false
    private var proj2Pos = SIMD3<Float>(2.4, 1.6, 2.6)
    private var proj2Target = SIMD3<Float>(-0.4, 0.5, -1.2)
    private var proj2Fov: Double = 38.0
    private var proj2Intensity: Double = 1.4

    private var ambient: Double = 0.18
    private var showFrustums: Bool = true
    private var yaw: Double = 24.0
    private var pitch: Double = 18.0
    private var distance: Double = 5.2
    private var fov: Double = 48.0

    private struct VenueUniforms {
        var viewProj: simd_float4x4
        var proj1VP: simd_float4x4
        var proj2VP: simd_float4x4
        var proj1PosAndIntensity: SIMD4<Float>
        var proj2PosAndIntensity: SIMD4<Float>
        var flags: SIMD4<Float> // x=p1On, y=p2On, z=ambient, w=0
    }

    private struct FrustumVert {
        var pos: SIMD4<Float>
        var col: SIMD4<Float>
    }

    private lazy var venuePipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "venueVS"),
              let fs = lib.makeFunction(name: "venueFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        d.depthAttachmentPixelFormat = .depth32Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var frustumPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "frustumVS"),
              let fs = lib.makeFunction(name: "frustumFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        d.colorAttachments[0].isBlendingEnabled = true
        d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        d.depthAttachmentPixelFormat = .depth32Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.venueScene = Self.makeDefaultVenue()
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .lessEqual
        dd.isDepthWriteEnabled = true
        self.depthState = context.device.makeDepthStencilState(descriptor: dd)
        self.outputTexture = try? context.makeTarget(width: width, height: height)
        self.fallbackCheckerTex = Self.makeTestPatternTex(device: context.device)
        self.fallbackBlackTex = Self.makeSolidTex(device: context.device, rgba: (0, 0, 0, 255))
        uploadVenueBuffers()
        updateBadge()
    }

    public var needsRender: Bool {
        dirty || !inputs.isEmpty
    }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        if textures.isEmpty && inputs.isEmpty { return }
        inputs = textures
        updateBadge()
        dirty = true
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let v = geometries["venue"] {
            if v.revision != venueRevision {
                venueScene = v.scene
                venueRevision = v.revision
                uploadVenueBuffers()
                dirty = true
            }
        } else if venueRevision != 0 {
            venueRevision = 0
            venueScene = Self.makeDefaultVenue()
            uploadVenueBuffers()
            dirty = true
        }
    }

    private func updateBadge() {
        let liveCount = (inputs["proj1"] != nil ? 1 : 0) + (inputs["proj2"] != nil ? 1 : 0)
        statusBadge = liveCount > 0 ? "Venue · \(liveCount) live proj" : "Venue Preview"
    }

    private func uploadVenueBuffers() {
        let dev = context.device
        let vBytes = max(MemoryLayout<ModelVertex>.stride * venueScene.vertices.count, 16)
        let iBytes = max(MemoryLayout<UInt32>.stride * venueScene.indices.count, 4)
        vertexBuffer = venueScene.vertices.withUnsafeBytes {
            guard let p = $0.baseAddress else { return nil }
            return dev.makeBuffer(bytes: p, length: vBytes, options: .storageModeShared)
        }
        indexBuffer = venueScene.indices.withUnsafeBytes {
            guard let p = $0.baseAddress else { return nil }
            return dev.makeBuffer(bytes: p, length: iBytes, options: .storageModeShared)
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("proj1_enabled", .bool, "Enable Projector 1", group: "Projector 1"),
            ParamSpec("proj1_x", .number(-10...10), "Projector 1 X position", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_y", .number(-5...10), "Projector 1 Y position", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_z", .number(-10...15), "Projector 1 Z position", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_target_x", .number(-10...10), "Projector 1 aim X", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_target_y", .number(-5...10), "Projector 1 aim Y", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_target_z", .number(-10...10), "Projector 1 aim Z", group: "Projector 1", step: 0.05, unbounded: true),
            ParamSpec("proj1_fov", .number(15...110), "Projector 1 throw FOV (degrees)", group: "Projector 1", step: 0.5),
            ParamSpec("proj1_intensity", .number(0...4), "Projector 1 lumen intensity", group: "Projector 1", step: 0.05),

            ParamSpec("proj2_enabled", .bool, "Enable Projector 2", group: "Projector 2"),
            ParamSpec("proj2_x", .number(-10...10), "Projector 2 X position", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_y", .number(-5...10), "Projector 2 Y position", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_z", .number(-10...15), "Projector 2 Z position", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_target_x", .number(-10...10), "Projector 2 aim X", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_target_y", .number(-5...10), "Projector 2 aim Y", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_target_z", .number(-10...10), "Projector 2 aim Z", group: "Projector 2", step: 0.05, unbounded: true),
            ParamSpec("proj2_fov", .number(15...110), "Projector 2 throw FOV (degrees)", group: "Projector 2", step: 0.5),
            ParamSpec("proj2_intensity", .number(0...4), "Projector 2 lumen intensity", group: "Projector 2", step: 0.05),

            ParamSpec("ambient", .number(0...1), "Venue ambient house light level", group: "Venue", step: 0.02),
            ParamSpec("show_frustums", .bool, "Draw virtual projector throw cones", group: "Venue"),
            ParamSpec("yaw", .number(-180...180), "Preview camera yaw", group: "Camera", step: 1, unbounded: true),
            ParamSpec("pitch", .number(-89...89), "Preview camera pitch", group: "Camera", step: 1),
            ParamSpec("distance", .number(1...25), "Preview camera distance", group: "Camera", step: 0.1),
            ParamSpec("fov", .number(20...100), "Preview camera FOV", group: "Camera", step: 1),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "proj1_enabled": .bool(proj1Enabled)
        case "proj1_x": .float(Double(proj1Pos.x))
        case "proj1_y": .float(Double(proj1Pos.y))
        case "proj1_z": .float(Double(proj1Pos.z))
        case "proj1_target_x": .float(Double(proj1Target.x))
        case "proj1_target_y": .float(Double(proj1Target.y))
        case "proj1_target_z": .float(Double(proj1Target.z))
        case "proj1_fov": .float(proj1Fov)
        case "proj1_intensity": .float(proj1Intensity)
        case "proj2_enabled": .bool(proj2Enabled)
        case "proj2_x": .float(Double(proj2Pos.x))
        case "proj2_y": .float(Double(proj2Pos.y))
        case "proj2_z": .float(Double(proj2Pos.z))
        case "proj2_target_x": .float(Double(proj2Target.x))
        case "proj2_target_y": .float(Double(proj2Target.y))
        case "proj2_target_z": .float(Double(proj2Target.z))
        case "proj2_fov": .float(proj2Fov)
        case "proj2_intensity": .float(proj2Intensity)
        case "ambient": .float(ambient)
        case "show_frustums": .bool(showFrustums)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "fov": .float(fov)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("proj1_enabled", .bool(let b)): proj1Enabled = b
        case ("proj1_x", .float(let v)): proj1Pos.x = Float(v)
        case ("proj1_y", .float(let v)): proj1Pos.y = Float(v)
        case ("proj1_z", .float(let v)): proj1Pos.z = Float(v)
        case ("proj1_target_x", .float(let v)): proj1Target.x = Float(v)
        case ("proj1_target_y", .float(let v)): proj1Target.y = Float(v)
        case ("proj1_target_z", .float(let v)): proj1Target.z = Float(v)
        case ("proj1_fov", .float(let v)): proj1Fov = min(max(v, 15), 110)
        case ("proj1_intensity", .float(let v)): proj1Intensity = min(max(v, 0), 4)
        case ("proj2_enabled", .bool(let b)): proj2Enabled = b
        case ("proj2_x", .float(let v)): proj2Pos.x = Float(v)
        case ("proj2_y", .float(let v)): proj2Pos.y = Float(v)
        case ("proj2_z", .float(let v)): proj2Pos.z = Float(v)
        case ("proj2_target_x", .float(let v)): proj2Target.x = Float(v)
        case ("proj2_target_y", .float(let v)): proj2Target.y = Float(v)
        case ("proj2_target_z", .float(let v)): proj2Target.z = Float(v)
        case ("proj2_fov", .float(let v)): proj2Fov = min(max(v, 15), 110)
        case ("proj2_intensity", .float(let v)): proj2Intensity = min(max(v, 0), 4)
        case ("ambient", .float(let v)): ambient = min(max(v, 0), 1)
        case ("show_frustums", .bool(let b)): showFrustums = b
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = min(max(v, 1), 25)
        case ("fov", .float(let v)): fov = min(max(v, 20), 100)
        default: return
        }
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        if outputTexture == nil { outputTexture = try? context.makeTarget(width: width, height: height) }
        if depthTarget == nil {
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
            dd.usage = [.renderTarget]; dd.storageMode = .private
            depthTarget = context.device.makeTexture(descriptor: dd)
        }
        guard let dst = outputTexture, let depthTex = depthTarget, let depthState,
              let pso = venuePipeline, let vb = vertexBuffer, let ib = indexBuffer else { return }

        var cam = Stage3DCamera()
        cam.yaw = yaw; cam.pitch = pitch; cam.distance = distance; cam.fov = fov
        cam.target = SIMD3(0, 0.5, -0.3)
        let aspect = Float(dst.width) / Float(max(1, dst.height))
        let viewProj = cam.viewProjection(aspect: aspect, nearZ: 0.05, farZ: 150.0)

        let p1VP = Self.projectorMatrix(pos: proj1Pos, target: proj1Target, fovDeg: Float(proj1Fov), aspect: 16.0 / 9.0)
        let p2VP = Self.projectorMatrix(pos: proj2Pos, target: proj2Target, fovDeg: Float(proj2Fov), aspect: 16.0 / 9.0)

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1.0

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setDepthStencilState(depthState)
        enc.setRenderPipelineState(pso)
        enc.setFrontFacing(.counterClockwise)
        enc.setCullMode(.none)

        var u = VenueUniforms(
            viewProj: viewProj,
            proj1VP: p1VP,
            proj2VP: p2VP,
            proj1PosAndIntensity: SIMD4(proj1Pos.x, proj1Pos.y, proj1Pos.z, Float(proj1Intensity)),
            proj2PosAndIntensity: SIMD4(proj2Pos.x, proj2Pos.y, proj2Pos.z, Float(proj2Intensity)),
            flags: SIMD4(proj1Enabled ? 1 : 0, proj2Enabled ? 1 : 0, Float(ambient), 0)
        )
        enc.setVertexBuffer(vb, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<VenueUniforms>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<VenueUniforms>.stride, index: 0)
        enc.setFragmentTexture(inputs["proj1"] ?? fallbackCheckerTex, index: 0)
        enc.setFragmentTexture(inputs["proj2"] ?? fallbackBlackTex, index: 1)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: venueScene.indices.count, indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0)

        // Optional projector frustum wireframe cones
        if showFrustums, let fPSO = frustumPipeline {
            var lines: [FrustumVert] = []
            if proj1Enabled {
                Self.appendFrustumLines(invVP: simd_inverse(p1VP), color: SIMD4(0.30, 0.78, 1.0, 0.65), into: &lines)
            }
            if proj2Enabled {
                Self.appendFrustumLines(invVP: simd_inverse(p2VP), color: SIMD4(1.0, 0.56, 0.25, 0.65), into: &lines)
            }
            if !lines.isEmpty, let fBuf = lines.withUnsafeBytes({ p -> MTLBuffer? in
                guard let base = p.baseAddress else { return nil }
                return context.device.makeBuffer(bytes: base, length: MemoryLayout<FrustumVert>.stride * lines.count, options: .storageModeShared)
            }) {
                enc.setRenderPipelineState(fPSO)
                var vp = viewProj
                enc.setVertexBuffer(fBuf, offset: 0, index: 0)
                enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lines.count)
            }
        }

        enc.endEncoding()
    }

    // MARK: - Default Architectural Venue Mesh & Projector Math

    private static func makeDefaultVenue() -> ModelSceneData {
        // Combine stage floor + back cyclorama projection screen + left/right scenic monoliths
        var allVerts: [ModelVertex] = []
        var allIdx: [UInt32] = []

        func addBox(w: Float, h: Float, d: Float, offset: SIMD3<Float>, rotYDeg: Float = 0) {
            var sp = ProceduralMeshBuilder.Spec()
            sp.shape = .box; sp.boxW = Double(w); sp.boxH = Double(h); sp.boxD = Double(d)
            let mesh = ProceduralMeshBuilder.build(sp)
            let base = UInt32(allVerts.count)
            let rad = rotYDeg * .pi / 180.0
            let cy = cos(rad), sy = sin(rad)
            for v in mesh.vertices {
                let p = SIMD3<Float>(v.position.x * cy - v.position.z * sy + offset.x,
                                     v.position.y + offset.y,
                                     v.position.x * sy + v.position.z * cy + offset.z)
                let n = SIMD3<Float>(v.normal.x * cy - v.normal.z * sy, v.normal.y, v.normal.x * sy + v.normal.z * cy)
                allVerts.append(ModelVertex(position: p, normal: n, uv: v.uv))
            }
            for idx in mesh.indices { allIdx.append(base + idx) }
        }

        addBox(w: 6.0, h: 0.12, d: 4.4, offset: SIMD3(0, -0.06, 0))              // Stage deck floor
        addBox(w: 4.2, h: 2.4, d: 0.14, offset: SIMD3(0, 1.2, -1.6))            // Back cyclorama screen
        addBox(w: 0.8, h: 2.0, d: 0.45, offset: SIMD3(-2.1, 1.0, -0.9), rotYDeg: 28) // Left scenic wing
        addBox(w: 0.8, h: 2.0, d: 0.45, offset: SIMD3(2.1, 1.0, -0.9), rotYDeg: -28) // Right scenic wing
        addBox(w: 0.9, h: 0.9, d: 0.9, offset: SIMD3(0, 0.45, -0.45), rotYDeg: 45)   // Center scenic cube

        return ModelSceneData(
            vertices: allVerts,
            indices: allIdx,
            submeshes: [ModelSubmesh(indexOffset: 0, indexCount: allIdx.count, materialIndex: 0)],
            materials: [ModelMaterial(name: "Venue")],
            minBounds: SIMD3(-3.0, -0.12, -2.2),
            maxBounds: SIMD3(3.0, 2.4, 2.2),
            formatLabel: "Venue"
        )
    }

    private static func projectorMatrix(pos: SIMD3<Float>, target: SIMD3<Float>, fovDeg: Float, aspect: Float) -> simd_float4x4 {
        let diff = target - pos
        let f = simd_length_squared(diff) > 1e-8 ? simd_normalize(diff) : SIMD3<Float>(0, 0, -1)
        let upRef = abs(f.y) > 0.98 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
        let s = simd_normalize(simd_cross(f, upRef))
        let u = simd_cross(s, f)
        let view = simd_float4x4(
            SIMD4(s.x, u.x, -f.x, 0),
            SIMD4(s.y, u.y, -f.y, 0),
            SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, pos), -simd_dot(u, pos), simd_dot(f, pos), 1)
        )
        let nearZ: Float = 0.25, farZ: Float = 14.0
        let ys = 1.0 / tan(fovDeg * .pi / 360.0)
        let xs = ys / max(aspect, 0.1)
        let zs = farZ / (nearZ - farZ)
        let proj = simd_float4x4(
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, nearZ * zs, 0)
        )
        return proj * view
    }

    private static func appendFrustumLines(invVP: simd_float4x4, color: SIMD4<Float>, into out: inout [FrustumVert]) {
        func unproject(_ x: Float, _ y: Float, _ z: Float) -> SIMD4<Float> {
            let v = invVP * SIMD4(x, y, z, 1)
            let w = abs(v.w) > 1e-5 ? v.w : 1
            return SIMD4(v.x / w, v.y / w, v.z / w, 1)
        }
        let n0 = unproject(-1, -1, 0), n1 = unproject(1, -1, 0), n2 = unproject(1, 1, 0), n3 = unproject(-1, 1, 0)
        let f0 = unproject(-1, -1, 0.72), f1 = unproject(1, -1, 0.72), f2 = unproject(1, 1, 0.72), f3 = unproject(-1, 1, 0.72)
        let pairs: [(SIMD4<Float>, SIMD4<Float>)] = [
            (n0, n1), (n1, n2), (n2, n3), (n3, n0),
            (f0, f1), (f1, f2), (f2, f3), (f3, f0),
            (n0, f0), (n1, f1), (n2, f2), (n3, f3),
        ]
        for (a, b) in pairs {
            out.append(FrustumVert(pos: a, col: color))
            out.append(FrustumVert(pos: b, col: color))
        }
    }

    private static func makeSolidTex(device: MTLDevice, rgba: (UInt8, UInt8, UInt8, UInt8)) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        d.usage = [.shaderRead]
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        var px: [UInt8] = [rgba.0, rgba.1, rgba.2, rgba.3]
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return t
    }

    private static func makeTestPatternTex(device: MTLDevice) -> MTLTexture? {
        let w = 128, h = 128
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let border = x < 4 || x >= w - 4 || y < 4 || y >= h - 4
                let grid = (x % 16 == 0) || (y % 16 == 0)
                let idx = (y * w + x) * 4
                if border {
                    px[idx] = 60; px[idx + 1] = 210; px[idx + 2] = 255; px[idx + 3] = 255
                } else if grid {
                    px[idx] = 200; px[idx + 1] = 220; px[idx + 2] = 240; px[idx + 3] = 255
                } else {
                    px[idx] = UInt8((x * 200) / w + 30)
                    px[idx + 1] = UInt8((y * 160) / h + 40)
                    px[idx + 2] = 210
                    px[idx + 3] = 255
                }
            }
        }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &px, bytesPerRow: w * 4)
        return t
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VenueVertIn {
        float4 position;
        float4 normal;
        float2 uv;
        float2 pad;
        float4 color;
    };

    struct VenueUniforms {
        float4x4 viewProj;
        float4x4 proj1VP;
        float4x4 proj2VP;
        float4 proj1PosAndIntensity;
        float4 proj2PosAndIntensity;
        float4 flags; // x=p1On, y=p2On, z=ambient
    };

    struct VenueVOut {
        float4 position [[position]];
        float3 worldPos;
        float3 worldNormal;
    };

    vertex VenueVOut venueVS(uint vid [[vertex_id]], const device VenueVertIn* verts [[buffer(0)]], constant VenueUniforms& u [[buffer(1)]]) {
        VenueVertIn v = verts[vid];
        VenueVOut o;
        o.position = u.viewProj * float4(v.position.xyz, 1.0);
        o.worldPos = v.position.xyz;
        o.worldNormal = normalize(v.normal.xyz);
        return o;
    }

    static inline float3 sampleProjector(float4x4 vp, float3 worldPos, float3 N, float3 projPos, float intensity, texture2d<float> tex) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 clip = vp * float4(worldPos, 1.0);
        if (clip.w <= 0.001) return float3(0.0);
        float3 ndc = clip.xyz / clip.w;
        if (ndc.z < 0.0 || ndc.z > 1.0) return float3(0.0);
        float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) return float3(0.0);
        float3 L = normalize(projPos - worldPos);
        float ndotl = max(dot(N, L), 0.0);
        if (ndotl <= 0.001) return float3(0.0);
        // Subtle 2% soft frustum edge feathering
        float edge = smoothstep(0.0, 0.02, uv.x) * smoothstep(0.0, 0.02, 1.0 - uv.x)
                   * smoothstep(0.0, 0.02, uv.y) * smoothstep(0.0, 0.02, 1.0 - uv.y);
        float4 sampleCol = tex.sample(s, uv);
        return sampleCol.rgb * ndotl * edge * intensity;
    }

    fragment float4 venueFS(
        VenueVOut in [[stage_in]],
        bool frontFacing [[front_facing]],
        constant VenueUniforms& u [[buffer(0)]],
        texture2d<float> proj1Tex [[texture(0)]],
        texture2d<float> proj2Tex [[texture(1)]]
    ) {
        float3 N = normalize(in.worldNormal);
        if (!frontFacing) N = -N;
        float3 baseSurface = float3(0.86, 0.87, 0.90);
        float3 keyDir = normalize(float3(0.4, 0.85, 0.5));
        float3 col = baseSurface * (u.flags.z * (0.45 + 0.55 * max(dot(N, keyDir), 0.0)));

        if (u.flags.x > 0.5) {
            col += baseSurface * sampleProjector(u.proj1VP, in.worldPos, N, u.proj1PosAndIntensity.xyz, u.proj1PosAndIntensity.w, proj1Tex);
        }
        if (u.flags.y > 0.5) {
            col += baseSurface * sampleProjector(u.proj2VP, in.worldPos, N, u.proj2PosAndIntensity.xyz, u.proj2PosAndIntensity.w, proj2Tex);
        }
        col = col / (col + float3(1.0));
        col = pow(max(col, 0.0), float3(1.0 / 2.2));
        return float4(col, 1.0);
    }

    struct FrustumVert {
        float4 pos;
        float4 col;
    };
    struct FrustumOut {
        float4 pos [[position]];
        float4 col;
    };
    vertex FrustumOut frustumVS(uint vid [[vertex_id]], const device FrustumVert* verts [[buffer(0)]], constant float4x4& vp [[buffer(1)]]) {
        FrustumOut o;
        o.pos = vp * float4(verts[vid].pos.xyz, 1.0);
        o.col = verts[vid].col;
        return o;
    }
    fragment float4 frustumFS(FrustumOut in [[stage_in]]) {
        return in.col;
    }
    """
}
