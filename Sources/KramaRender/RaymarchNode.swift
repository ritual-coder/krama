import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Spatial **Raymarch SDF** node (`raymarch`): renders analytic Signed Distance Fields
/// (`Metaballs`, `Smooth Primitives`, `Mandelbulb`, `Menger Sponge`, `Gyroid Sphere`, `Twisted Torus`,
/// and **`Custom Mesh SDF`** baked from any wired 3D geometry via GPU solid-angle 3D SDF voxelization)
/// with per-scene tailored controls and real hardware depth writing (`[[depth(any)]]`) so SDF shapes
/// intersect and occlude seamlessly with polygon meshes and Gaussian splats in `Render 3D` and the 3D Stage.
@MainActor
public final class RaymarchNode: CanvasNode, GeometryInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let geometryInputPortNames: [String] = ["geometry"]

    public enum SDFScene: String, CaseIterable, Sendable {
        case metaballs = "Metaballs"
        case smoothPrimitives = "Smooth Primitives"
        case mandelbulb = "Mandelbulb"
        case mengerSponge = "Menger Sponge"
        case gyroidSphere = "Gyroid Sphere"
        case twistedTorus = "Twisted Torus"
        case customMesh = "Custom Mesh SDF"

        public var shaderIndex: UInt32 {
            switch self {
            case .metaballs: 0
            case .smoothPrimitives: 1
            case .mandelbulb: 2
            case .mengerSponge: 3
            case .gyroidSphere: 4
            case .twistedTorus: 5
            case .customMesh: 6
            }
        }
    }

    public enum MeshBlendMode: String, CaseIterable, Sendable {
        case customOnly = "Custom Only"
        case smoothUnion = "Smooth Union"
        case smoothSubtract = "Smooth Subtract"
        case smoothIntersect = "Smooth Intersect"

        public var shaderIndex: UInt32 {
            switch self {
            case .customOnly: 0
            case .smoothUnion: 1
            case .smoothSubtract: 2
            case .smoothIntersect: 3
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "scene": .string(SDFScene.metaballs.rawValue),
        "scale": .float(1.0),
        "speed": .float(1.0),
        "max_steps": .float(80.0),

        // Metaballs
        "ball_count": .float(5.0),
        "ball_radius": .float(0.32),
        "orbit_radius": .float(0.48),
        "smooth_k": .float(0.42),

        // Smooth Primitives
        "torus_radius": .float(0.58),
        "torus_thickness": .float(0.17),
        "box_size": .float(0.28),
        "box_roundness": .float(0.06),
        "sphere_radius": .float(0.34),

        // Mandelbulb
        "bulb_power": .float(8.0),
        "bulb_iterations": .float(6.0),
        "bulb_bailout": .float(2.2),
        "bulb_wobble": .float(0.5),

        // Menger Sponge
        "menger_iterations": .float(3.0),
        "menger_size": .float(0.68),
        "menger_hole": .float(1.0),
        "menger_roundness": .float(0.02),
        "menger_twist": .float(0.0),

        // Gyroid Sphere
        "gyroid_radius": .float(0.82),
        "gyroid_freq": .float(9.0),
        "gyroid_thickness": .float(0.065),
        "gyroid_shell": .bool(false),

        // Twisted Torus
        "twist_amount": .float(3.5),
        "rib_count": .float(6.0),
        "rib_depth": .float(0.045),

        // Custom Mesh SDF
        "mesh_blend_mode": .string(MeshBlendMode.customOnly.rawValue),
        "mesh_rounding": .float(0.03),
        "mesh_twist": .float(0.0),
        "mesh_gyroid_carve": .float(0.0),
        "mesh_onion": .float(0.0),

        // Transform
        "pos_x": .float(0.0),
        "pos_y": .float(0.0),
        "pos_z": .float(0.0),
        "rot_x": .float(0.0),
        "rot_y": .float(0.0),
        "rot_z": .float(0.0),

        // Material
        "base_color": .string("#D8E2F2FF"),
        "accent_color": .string("#3E8EFFFF"),
        "metallic": .float(0.35),
        "roughness": .float(0.22),
        "fresnel_glow": .float(0.65),
        "visible": .bool(true),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String? = "Raymarch · Metaballs"
    public private(set) var stageRevision: UInt64 = 1

    private let context: RenderContext
    private var stagePipelines: [UInt64: MTLRenderPipelineState] = [:]
    private let depthWriteStateStandard: MTLDepthStencilState?
    private let depthWriteStateReverseZ: MTLDepthStencilState?
    private let previewDepthTexture: MTLTexture?
    private let library: MTLLibrary?
    private let voxelizePSO: MTLComputePipelineState?
    private let fallbackSDFVolume: MTLTexture?

    // Baked 3D SDF Volume for Custom Geometry Input (48×48×48 r16Float)
    private var customSDFVolume: MTLTexture?
    private var hasCustomMeshSDF: Bool = false
    private var wiredGeoRevision: UInt64 = 0
    private var userExplicitlyChoseScene = false
    private static let sdfVolumeDim = 48

    // Parameters — Shared
    public private(set) var sceneKind: SDFScene = .metaballs
    private var scale: Double = 1.0
    private var speed: Double = 1.0
    private var maxSteps: Int = 80

    // Parameters — Metaballs & shared smooth blend
    private var ballCount: Int = 5
    private var ballRadius: Double = 0.32
    private var orbitRadius: Double = 0.48
    private var smoothK: Double = 0.42

    // Parameters — Smooth Primitives & Twisted Torus
    private var torusRadius: Double = 0.58
    private var torusThickness: Double = 0.17
    private var boxSize: Double = 0.28
    private var boxRoundness: Double = 0.06
    private var sphereRadius: Double = 0.34
    private var twistAmount: Double = 3.5
    private var ribCount: Double = 6.0
    private var ribDepth: Double = 0.045

    // Parameters — Mandelbulb
    private var bulbPower: Double = 8.0
    private var bulbIterations: Int = 6
    private var bulbBailout: Double = 2.2
    private var bulbWobble: Double = 0.5

    // Parameters — Menger Sponge
    private var mengerIterations: Int = 3
    private var mengerSize: Double = 0.68
    private var mengerHole: Double = 1.0
    private var mengerRoundness: Double = 0.02
    private var mengerTwist: Double = 0.0

    // Parameters — Gyroid Sphere
    private var gyroidRadius: Double = 0.82
    private var gyroidFreq: Double = 9.0
    private var gyroidThickness: Double = 0.065
    private var gyroidShell: Bool = false

    // Parameters — Custom Mesh SDF
    private var meshBlendMode: MeshBlendMode = .customOnly
    private var meshRounding: Double = 0.03
    private var meshTwist: Double = 0.0
    private var meshGyroidCarve: Double = 0.0
    private var meshOnion: Double = 0.0

    // Parameters — Transform & Material
    public var posX: Double = 0.0
    public var posY: Double = 0.0
    public var posZ: Double = 0.0
    public var rotX: Double = 0.0
    public var rotY: Double = 0.0
    public var rotZ: Double = 0.0
    private var baseColorHex: String = "#D8E2F2FF"
    private var accentColorHex: String = "#3E8EFFFF"
    private var metallic: Double = 0.35
    private var roughness: Double = 0.22
    private var fresnelGlow: Double = 0.65
    public private(set) var visible: Bool = true

    private var animTime: Double = 0.0
    private var lastTick: CFTimeInterval = CACurrentMediaTime()
    private var dirty = true

    private struct GPUTriangle {
        var a: SIMD4<Float>
        var b: SIMD4<Float>
        var c: SIMD4<Float>
    }

    private struct VoxelizeUniforms {
        var volumeDim: UInt32
        var triangleCount: UInt32
        var domainHalfExtent: Float
        var pad: Float = 0
    }

    private struct RaymarchUniforms {
        var invViewProj: simd_float4x4
        var viewProj: simd_float4x4
        var invModel: simd_float4x4
        var model: simd_float4x4
        var cameraPos: SIMD4<Float>      // xyz = camera world pos, w = time
        var baseColor: SIMD4<Float>      // rgb = base color, w = metallic
        var accentColor: SIMD4<Float>    // rgb = accent color, w = roughness
        var sceneParamsA: SIMD4<Float>   // scene-specific floats 0..3
        var sceneParamsB: SIMD4<Float>   // scene-specific floats 4..7
        var customParams: SIMD4<Float>   // x = meshRounding, y = meshTwist, z = meshGyroidCarve, w = meshOnion
        var renderParams: SIMD4<Float>   // x = smoothK, y = fresnelGlow, z = scale, w = domainHalfExtent
        var flags: SIMD4<UInt32>         // x = sceneIndex, y = maxSteps, z = hasCustomSDF, w = meshBlendMode
        var depthFlags: SIMD4<UInt32>    // x = reverseZ (1 for Satin stage, 0 for standard Z preview), y..w = 0
    }

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil)
        self.library = lib
        if let fn = lib?.makeFunction(name: "voxelizeMeshSDFCS") {
            self.voxelizePSO = try? context.device.makeComputePipelineState(function: fn)
        } else {
            self.voxelizePSO = nil
        }

        let dsdStd = MTLDepthStencilDescriptor()
        dsdStd.depthCompareFunction = .less
        dsdStd.isDepthWriteEnabled = true
        self.depthWriteStateStandard = context.device.makeDepthStencilState(descriptor: dsdStd)

        let dsdRev = MTLDepthStencilDescriptor()
        dsdRev.depthCompareFunction = .greaterEqual
        dsdRev.isDepthWriteEnabled = true
        self.depthWriteStateReverseZ = context.device.makeDepthStencilState(descriptor: dsdRev)
        self.outputTexture = try? context.makeTarget(width: 640, height: 360)

        let dd = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: 640, height: 360, mipmapped: false
        )
        dd.usage = [.renderTarget]
        dd.storageMode = .private
        self.previewDepthTexture = context.device.makeTexture(descriptor: dd)

        // 1×1×1 fallback 3D texture storing +2.0 so unbound texture3d reads stay valid
        let fd = MTLTextureDescriptor()
        fd.textureType = .type3D
        fd.pixelFormat = .r32Float
        fd.width = 1; fd.height = 1; fd.depth = 1
        fd.usage = [.shaderRead]
        fd.storageMode = .shared
        let fTex = context.device.makeTexture(descriptor: fd)
        var farVal: Float = 2.0
        fTex?.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &farVal, bytesPerRow: 4, bytesPerImage: 4)
        self.fallbackSDFVolume = fTex

        updateStatusBadge()
    }

    public var isStageAnimated: Bool {
        visible && abs(speed) > 1e-4
    }

    public var needsRender: Bool {
        dirty || isStageAnimated
    }

    public var worldPosition: SIMD3<Float> {
        SIMD3(Float(posX), Float(posY), Float(posZ))
    }

    public var boundingRadius: Float {
        Float(max(0.25, scale)) * 1.15
    }

    public func worldBoundingBox() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let r = SIMD3<Float>(repeating: boundingRadius)
        return (worldPosition - r, worldPosition + r)
    }

    // MARK: - 3D Stage Gizmo Transform Helpers

    public func translateBy(_ delta: SIMD3<Float>) {
        guard simd_length_squared(delta) > 1e-12 else { return }
        posX += Double(delta.x)
        posY += Double(delta.y)
        posZ += Double(delta.z)
        stageRevision &+= 1
        dirty = true
    }

    public func rotateBy(deltaDegrees deg: SIMD3<Float>) {
        guard simd_length_squared(deg) > 1e-10 else { return }
        rotX += Double(deg.x)
        rotY += Double(deg.y)
        rotZ += Double(deg.z)
        stageRevision &+= 1
        dirty = true
    }

    public func scaleUniformlyBy(factor: Double) {
        guard factor.isFinite, factor > 0.001 else { return }
        scale = min(max(scale * factor, 0.1), 10.0)
        stageRevision &+= 1
        dirty = true
    }

    public func scaleAxis(_ axis: Int, factor: Double) {
        scaleUniformlyBy(factor: factor)
    }

    // MARK: - Custom Mesh Geometry Input -> GPU 3D SDF Volume Voxelizer

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let src = geometries["geometry"] {
            if src.revision != wiredGeoRevision {
                wiredGeoRevision = src.revision
                bakeCustomMeshSDF(src.scene)
                if !userExplicitlyChoseScene && sceneKind != .customMesh {
                    sceneKind = .customMesh
                }
                stageRevision &+= 1
                dirty = true
                updateStatusBadge()
            }
        } else if hasCustomMeshSDF {
            wiredGeoRevision = 0
            hasCustomMeshSDF = false
            customSDFVolume = nil
            stageRevision &+= 1
            dirty = true
            updateStatusBadge()
        }
    }

    private func bakeCustomMeshSDF(_ mesh: ModelSceneData) {
        let verts = mesh.vertices
        let idxs = mesh.indices
        let totalTris = idxs.count / 3
        guard totalTris > 0, !verts.isEmpty, let pso = voxelizePSO else {
            hasCustomMeshSDF = false
            return
        }

        // Normalize mesh into [-0.82, +0.82]^3 so any shape fits cleanly inside our [-1.25, +1.25]^3 SDF volume
        let center = (mesh.minBounds + mesh.maxBounds) * 0.5
        let extent = mesh.maxBounds - mesh.minBounds
        let maxSpan = max(extent.x, max(extent.y, extent.z), 1e-4)
        let normScale: Float = 1.64 / maxSpan

        // Cap triangles to 3,072 representative triangles via uniform striding so baking stays instant (~4 ms)
        let maxTris = 3072
        let strideStep = max(1, totalTris / maxTris)
        var gpuTris: [GPUTriangle] = []
        gpuTris.reserveCapacity(min(totalTris, maxTris))
        var t = 0
        while t < totalTris {
            let i0 = Int(idxs[t * 3]), i1 = Int(idxs[t * 3 + 1]), i2 = Int(idxs[t * 3 + 2])
            if i0 < verts.count && i1 < verts.count && i2 < verts.count {
                let p0 = (SIMD3<Float>(verts[i0].position.x, verts[i0].position.y, verts[i0].position.z) - center) * normScale
                let p1 = (SIMD3<Float>(verts[i1].position.x, verts[i1].position.y, verts[i1].position.z) - center) * normScale
                let p2 = (SIMD3<Float>(verts[i2].position.x, verts[i2].position.y, verts[i2].position.z) - center) * normScale
                gpuTris.append(GPUTriangle(
                    a: SIMD4(p0.x, p0.y, p0.z, 0),
                    b: SIMD4(p1.x, p1.y, p1.z, 0),
                    c: SIMD4(p2.x, p2.y, p2.z, 0)
                ))
            }
            t += strideStep
        }
        guard !gpuTris.isEmpty else {
            hasCustomMeshSDF = false
            return
        }

        let dim = Self.sdfVolumeDim
        if customSDFVolume == nil {
            let td = MTLTextureDescriptor()
            td.textureType = .type3D
            td.pixelFormat = .r32Float
            td.width = dim
            td.height = dim
            td.depth = dim
            td.usage = [.shaderWrite, .shaderRead]
            td.storageMode = .private
            customSDFVolume = context.device.makeTexture(descriptor: td)
        }
        guard let volumeTex = customSDFVolume,
              let triBuf = gpuTris.withUnsafeBytes({
                  context.device.makeBuffer(bytes: $0.baseAddress!, length: gpuTris.count * MemoryLayout<GPUTriangle>.stride, options: .storageModeShared)
              }),
              let cb = context.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            hasCustomMeshSDF = false
            return
        }

        var u = VoxelizeUniforms(volumeDim: UInt32(dim), triangleCount: UInt32(gpuTris.count), domainHalfExtent: 1.25)
        enc.setComputePipelineState(pso)
        enc.setBuffer(triBuf, offset: 0, index: 0)
        enc.setBytes(&u, length: MemoryLayout<VoxelizeUniforms>.stride, index: 1)
        enc.setTexture(volumeTex, index: 0)
        let tg = MTLSize(width: 4, height: 4, depth: 4)
        let groups = MTLSize(width: (dim + 3) / 4, height: (dim + 3) / 4, depth: (dim + 3) / 4)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        hasCustomMeshSDF = true
    }

    private func updateStatusBadge() {
        if !visible {
            statusBadge = "Raymarch · Hidden"
            return
        }
        if hasCustomMeshSDF && sceneKind != .customMesh && meshBlendMode != .customOnly {
            statusBadge = "Raymarch · \(sceneKind.rawValue) + Mesh"
        } else {
            statusBadge = "Raymarch · \(sceneKind.rawValue)"
        }
    }

    private func modelMatrix() -> simd_float4x4 {
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(Float(posX), Float(posY), Float(posZ), 1)
        let r = Model3DNode.eulerMatrix(rxDeg: Float(rotX), ryDeg: Float(rotY), rzDeg: Float(rotZ))
        let s = Float(max(0.05, scale))
        let sm = simd_float4x4(diagonal: SIMD4(s, s, s, 1))
        return t * r * sm
    }

    private func pipeline(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) -> MTLRenderPipelineState? {
        let key = (UInt64(colorFormat.rawValue) << 32) ^ (UInt64(depthFormat.rawValue) << 8) ^ UInt64(sampleCount)
        if let existing = stagePipelines[key] { return existing }
        guard let lib = library,
              let vs = lib.makeFunction(name: "raymarchVS"),
              let fs = lib.makeFunction(name: "raymarchFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.rasterSampleCount = max(1, sampleCount)
        d.colorAttachments[0].pixelFormat = colorFormat
        d.depthAttachmentPixelFormat = depthFormat
        guard let pso = try? context.device.makeRenderPipelineState(descriptor: d) else { return nil }
        stagePipelines[key] = pso
        return pso
    }

    private func stepClock() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 0), 0.1)
        lastTick = now
        if abs(speed) > 1e-4 {
            animTime += dt * speed
        }
    }

    private func buildUniforms(
        viewProjection: simd_float4x4,
        cameraPosition: SIMD3<Float>,
        reverseZ: Bool,
        linearOutput: Bool
    ) -> RaymarchUniforms {
        let m = modelMatrix()
        let invM = simd_inverse(m)
        let invVP = simd_inverse(viewProjection)
        let baseCol = RGBColor(hex: baseColorHex) ?? RGBColor(r: 0.85, g: 0.89, b: 0.95, a: 1)
        let accCol = RGBColor(hex: accentColorHex) ?? RGBColor(r: 0.24, g: 0.56, b: 1.0, a: 1)
        let baseRGB = SIMD3<Float>(Float(baseCol.r), Float(baseCol.g), Float(baseCol.b))
        let accRGB = SIMD3<Float>(Float(accCol.r), Float(accCol.g), Float(accCol.b))
        let outBase = linearOutput ? RenderContext.srgbToLinear3(baseRGB) : baseRGB
        let outAcc = linearOutput ? RenderContext.srgbToLinear3(accRGB) : accRGB

        let pA: SIMD4<Float>
        let pB: SIMD4<Float>
        switch sceneKind {
        case .metaballs:
            pA = SIMD4(Float(ballCount), Float(ballRadius), Float(orbitRadius), Float(smoothK))
            pB = .zero
        case .smoothPrimitives:
            pA = SIMD4(Float(torusRadius), Float(torusThickness), Float(boxSize), Float(boxRoundness))
            pB = SIMD4(Float(sphereRadius), Float(smoothK), 0, 0)
        case .mandelbulb:
            pA = SIMD4(Float(bulbPower), Float(bulbIterations), Float(bulbBailout), Float(bulbWobble))
            pB = .zero
        case .mengerSponge:
            pA = SIMD4(Float(mengerIterations), Float(mengerSize), Float(mengerHole), Float(mengerRoundness))
            pB = SIMD4(Float(mengerTwist), 0, 0, 0)
        case .gyroidSphere:
            pA = SIMD4(Float(gyroidRadius), Float(gyroidFreq), Float(gyroidThickness), gyroidShell ? 1.0 : 0.0)
            pB = .zero
        case .twistedTorus:
            pA = SIMD4(Float(torusRadius), Float(torusThickness), Float(twistAmount), Float(ribCount))
            pB = SIMD4(Float(ribDepth), 0, 0, 0)
        case .customMesh:
            pA = SIMD4(Float(ballCount), Float(ballRadius), Float(orbitRadius), Float(smoothK))
            pB = .zero
        }

        let effectiveBlendMode: UInt32 = (sceneKind == .customMesh) ? 0 : meshBlendMode.shaderIndex
        return RaymarchUniforms(
            invViewProj: invVP,
            viewProj: viewProjection,
            invModel: invM,
            model: m,
            cameraPos: SIMD4(cameraPosition.x, cameraPosition.y, cameraPosition.z, Float(animTime)),
            baseColor: SIMD4(outBase.x, outBase.y, outBase.z, Float(metallic)),
            accentColor: SIMD4(outAcc.x, outAcc.y, outAcc.z, Float(roughness)),
            sceneParamsA: pA,
            sceneParamsB: pB,
            customParams: SIMD4(Float(meshRounding), Float(meshTwist), Float(meshGyroidCarve), Float(meshOnion)),
            renderParams: SIMD4(Float(smoothK), Float(fresnelGlow), Float(max(0.05, scale)), 1.25),
            flags: SIMD4(sceneKind.shaderIndex, UInt32(min(max(maxSteps, 16), 160)), hasCustomMeshSDF ? 1 : 0, effectiveBlendMode),
            depthFlags: SIMD4(reverseZ ? 1 : 0, 0, 0, 0)
        )
    }

    /// Encodes the SDF raymarch directly into an existing 3D color + depth target (3D Stage or `Render 3D`),
    /// testing against Satin's Reverse-Z polygon depth AND writing exact Reverse-Z SDF depth for downstream compositing.
    public func encodeStagePass(
        on commandBuffer: MTLCommandBuffer,
        colorTarget: MTLTexture,
        depthTexture: MTLTexture?,
        viewport: MTLViewport,
        viewProjection: simd_float4x4,
        cameraPosition: SIMD3<Float>,
        nearZ: Float = 0.05,
        farZ: Float = 180.0,
        reverseZ: Bool = true
    ) {
        guard visible else { return }
        stepClock()
        let sampleCount = max(1, colorTarget.sampleCount)
        let useDepth = (depthTexture != nil && depthTexture?.sampleCount == sampleCount)
        let depthFmt: MTLPixelFormat = useDepth ? (depthTexture?.pixelFormat ?? .invalid) : .invalid
        guard let pso = pipeline(
            colorFormat: colorTarget.pixelFormat,
            depthFormat: depthFmt,
            sampleCount: sampleCount
        ) else { return }

        let isLinearHDR = (colorTarget.pixelFormat == .rgba16Float || colorTarget.pixelFormat == .rgba32Float)
        var u = buildUniforms(
            viewProjection: viewProjection,
            cameraPosition: cameraPosition,
            reverseZ: reverseZ,
            linearOutput: isLinearHDR
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = colorTarget
        rpd.colorAttachments[0].loadAction = .load
        rpd.colorAttachments[0].storeAction = .store
        if useDepth, let depthTexture {
            rpd.depthAttachment.texture = depthTexture
            rpd.depthAttachment.loadAction = .load
            rpd.depthAttachment.storeAction = .store
        }

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setViewport(viewport)
        enc.setRenderPipelineState(pso)
        if useDepth, let ds = reverseZ ? depthWriteStateReverseZ : depthWriteStateStandard {
            enc.setDepthStencilState(ds)
        }
        enc.setFragmentBytes(&u, length: MemoryLayout<RaymarchUniforms>.stride, index: 0)
        enc.setFragmentTexture(customSDFVolume ?? fallbackSDFVolume, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let dst = outputTexture, let depthTex = previewDepthTexture else { return }
        dirty = false
        stepClock()

        let w = dst.width, h = dst.height
        let aspect = Float(w) / Float(max(1, h))
        var cam = Stage3DCamera()
        cam.yaw = 24
        cam.pitch = 16
        cam.distance = 3.2
        let vp = cam.viewProjection(aspect: aspect)
        let eye = cam.eyePosition()

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dst
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1.0)
        rpd.depthAttachment.texture = depthTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .store
        rpd.depthAttachment.clearDepth = 1.0

        guard let pso = pipeline(colorFormat: dst.pixelFormat, depthFormat: depthTex.pixelFormat, sampleCount: 1),
              let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }

        var u = buildUniforms(viewProjection: vp, cameraPosition: eye, reverseZ: false, linearOutput: false)
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1))
        enc.setRenderPipelineState(pso)
        if let ds = depthWriteStateStandard { enc.setDepthStencilState(ds) }
        enc.setFragmentBytes(&u, length: MemoryLayout<RaymarchUniforms>.stride, index: 0)
        enc.setFragmentTexture(customSDFVolume ?? fallbackSDFVolume, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    // MARK: - Scene-Specific Inspector Parameters

    public var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            ParamSpec("scene", .choice(SDFScene.allCases.map(\.rawValue)), "Analytic SDF shape or wired Custom Mesh SDF volume", group: "Raymarch"),
            ParamSpec("scale", .number(0.1...10.0), "Uniform SDF world scale", group: "Raymarch", step: 0.02),
            ParamSpec("speed", .number(-4.0...4.0), "Animation speed (0 = static)", group: "Raymarch", step: 0.05),
            ParamSpec("max_steps", .number(24...160), "Maximum raymarch steps per pixel", group: "Raymarch", step: 4),
        ]

        // Tailored controls strictly for the selected SDF choice!
        switch sceneKind {
        case .metaballs:
            specs += [
                ParamSpec("ball_count", .number(2...10), "Number of orbiting metaballs", group: "Metaballs", step: 1),
                ParamSpec("ball_radius", .number(0.1...0.8), "Individual metaball radius", group: "Metaballs", step: 0.01),
                ParamSpec("orbit_radius", .number(0.05...1.4), "Orbit spread radius", group: "Metaballs", step: 0.01),
                ParamSpec("smooth_k", .number(0.01...1.5), "Organic liquid smooth-min blend factor", group: "Metaballs", step: 0.01),
            ]
        case .smoothPrimitives:
            specs += [
                ParamSpec("torus_radius", .number(0.15...1.2), "Torus major radius", group: "Smooth Primitives", step: 0.01),
                ParamSpec("torus_thickness", .number(0.04...0.5), "Torus tube thickness", group: "Smooth Primitives", step: 0.005),
                ParamSpec("box_size", .number(0.08...0.8), "Orbiting box half-size", group: "Smooth Primitives", step: 0.01),
                ParamSpec("box_roundness", .number(0.0...0.25), "Box edge bevel roundness", group: "Smooth Primitives", step: 0.005),
                ParamSpec("sphere_radius", .number(0.08...0.8), "Orbiting sphere radius", group: "Smooth Primitives", step: 0.01),
                ParamSpec("smooth_k", .number(0.01...1.5), "Smooth-min blend radius between primitives", group: "Smooth Primitives", step: 0.01),
            ]
        case .mandelbulb:
            specs += [
                ParamSpec("bulb_power", .number(2.0...16.0), "Fractal exponent power (classic Mandelbulb = 8)", group: "Mandelbulb", step: 0.1),
                ParamSpec("bulb_iterations", .number(2...10), "Fractal recursion depth", group: "Mandelbulb", step: 1),
                ParamSpec("bulb_bailout", .number(1.5...4.0), "Escape bailout radius", group: "Mandelbulb", step: 0.05),
                ParamSpec("bulb_wobble", .number(0.0...3.0), "Animated power breathing amplitude", group: "Mandelbulb", step: 0.05),
            ]
        case .mengerSponge:
            specs += [
                ParamSpec("menger_iterations", .number(1...5), "Recursive cross-carving subdivisions", group: "Menger Sponge", step: 1),
                ParamSpec("menger_size", .number(0.3...1.1), "Outer cube half-size", group: "Menger Sponge", step: 0.01),
                ParamSpec("menger_hole", .number(0.5...1.4), "Carved tunnel opening scale", group: "Menger Sponge", step: 0.01),
                ParamSpec("menger_roundness", .number(0.0...0.15), "Bevel edge rounding", group: "Menger Sponge", step: 0.005),
                ParamSpec("menger_twist", .number(-4.0...4.0), "Vertical twist deformation", group: "Menger Sponge", step: 0.05),
            ]
        case .gyroidSphere:
            specs += [
                ParamSpec("gyroid_radius", .number(0.2...1.2), "Bounding sphere radius", group: "Gyroid Sphere", step: 0.01),
                ParamSpec("gyroid_freq", .number(2.0...22.0), "Gyroid lattice spatial frequency", group: "Gyroid Sphere", step: 0.2),
                ParamSpec("gyroid_thickness", .number(0.01...0.25), "Lattice wall thickness", group: "Gyroid Sphere", step: 0.005),
                ParamSpec("gyroid_shell", .bool, "Hollow outer shell instead of solid carved core", group: "Gyroid Sphere"),
            ]
        case .twistedTorus:
            specs += [
                ParamSpec("torus_radius", .number(0.15...1.2), "Torus major radius", group: "Twisted Torus", step: 0.01),
                ParamSpec("torus_thickness", .number(0.04...0.5), "Tube radius", group: "Twisted Torus", step: 0.005),
                ParamSpec("twist_amount", .number(0.0...12.0), "Helical twist rate", group: "Twisted Torus", step: 0.1),
                ParamSpec("rib_count", .number(0...16), "Sculpted surface rib count", group: "Twisted Torus", step: 1),
                ParamSpec("rib_depth", .number(0.0...0.18), "Rib extrusion depth", group: "Twisted Torus", step: 0.005),
            ]
        case .customMesh:
            break
        }

        // Custom Mesh SDF controls appear in Custom Mesh mode OR whenever a custom geometry is wired!
        if sceneKind == .customMesh || hasCustomMeshSDF {
            if sceneKind != .customMesh {
                specs.append(ParamSpec("mesh_blend_mode", .choice(MeshBlendMode.allCases.map(\.rawValue)),
                                       "How wired custom geometry combines with the selected SDF scene", group: "Custom Mesh SDF"))
                specs.append(ParamSpec("smooth_k", .number(0.01...1.5), "Smooth boolean blend radius", group: "Custom Mesh SDF", step: 0.01))
            }
            specs += [
                ParamSpec("mesh_rounding", .number(-0.15...0.25), "Smooth SDF inflate / bevel rounding on wired mesh", group: "Custom Mesh SDF", step: 0.005),
                ParamSpec("mesh_twist", .number(-6.0...6.0), "Helical twist deformation applied to wired mesh", group: "Custom Mesh SDF", step: 0.05),
                ParamSpec("mesh_gyroid_carve", .number(0.0...1.0), "Carve organic animated gyroid lattice through wired mesh", group: "Custom Mesh SDF", step: 0.02),
                ParamSpec("mesh_onion", .number(0.0...0.2), "Hollow onion shell wall thickness (0 = solid)", group: "Custom Mesh SDF", step: 0.005),
            ]
        }

        specs += [
            ParamSpec("pos_x", .number(-20...20), "World X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "World Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "World Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "X rotation (degrees)", group: "Transform", step: 0.5, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Y rotation (degrees)", group: "Transform", step: 0.5, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Z rotation (degrees)", group: "Transform", step: 0.5, unbounded: true),

            ParamSpec("base_color", .color, "Primary surface albedo", group: "Material"),
            ParamSpec("accent_color", .color, "Rim / Fresnel / orbit-trap accent color", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic specular tint", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("fresnel_glow", .number(0...3), "Rim glow intensity", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show in Render 3D / 3D Stage", group: "Material"),
        ]
        return specs
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "scene": .string(sceneKind.rawValue)
        case "scale": .float(scale)
        case "speed": .float(speed)
        case "max_steps": .float(Double(maxSteps))
        case "ball_count": .float(Double(ballCount))
        case "ball_radius": .float(ballRadius)
        case "orbit_radius": .float(orbitRadius)
        case "smooth_k": .float(smoothK)
        case "torus_radius": .float(torusRadius)
        case "torus_thickness": .float(torusThickness)
        case "box_size": .float(boxSize)
        case "box_roundness": .float(boxRoundness)
        case "sphere_radius": .float(sphereRadius)
        case "bulb_power": .float(bulbPower)
        case "bulb_iterations": .float(Double(bulbIterations))
        case "bulb_bailout": .float(bulbBailout)
        case "bulb_wobble": .float(bulbWobble)
        case "menger_iterations": .float(Double(mengerIterations))
        case "menger_size": .float(mengerSize)
        case "menger_hole": .float(mengerHole)
        case "menger_roundness": .float(mengerRoundness)
        case "menger_twist": .float(mengerTwist)
        case "gyroid_radius": .float(gyroidRadius)
        case "gyroid_freq": .float(gyroidFreq)
        case "gyroid_thickness": .float(gyroidThickness)
        case "gyroid_shell": .bool(gyroidShell)
        case "twist_amount": .float(twistAmount)
        case "rib_count": .float(ribCount)
        case "rib_depth": .float(ribDepth)
        case "mesh_blend_mode": .string(meshBlendMode.rawValue)
        case "mesh_rounding": .float(meshRounding)
        case "mesh_twist": .float(meshTwist)
        case "mesh_gyroid_carve": .float(meshGyroidCarve)
        case "mesh_onion": .float(meshOnion)
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "pos_z": .float(posZ)
        case "rot_x": .float(rotX)
        case "rot_y": .float(rotY)
        case "rot_z": .float(rotZ)
        case "base_color": .string(baseColorHex)
        case "accent_color": .string(accentColorHex)
        case "metallic": .float(metallic)
        case "roughness": .float(roughness)
        case "fresnel_glow": .float(fresnelGlow)
        case "visible": .bool(visible)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("scene", .string(let s)):
            if let k = SDFScene.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                sceneKind = k
                userExplicitlyChoseScene = true
            } else { return }
        case ("scale", .float(let v)): scale = min(max(v, 0.1), 10.0)
        case ("speed", .float(let v)): speed = min(max(v, -4.0), 4.0)
        case ("max_steps", .float(let v)): maxSteps = Int(clampingRounded: v, to: 24...160)
        case ("ball_count", .float(let v)): ballCount = Int(clampingRounded: v, to: 2...10)
        case ("ball_radius", .float(let v)): ballRadius = min(max(v, 0.1), 0.8)
        case ("orbit_radius", .float(let v)): orbitRadius = min(max(v, 0.05), 1.4)
        case ("smooth_k", .float(let v)): smoothK = min(max(v, 0.01), 1.5)
        case ("torus_radius", .float(let v)): torusRadius = min(max(v, 0.15), 1.2)
        case ("torus_thickness", .float(let v)): torusThickness = min(max(v, 0.04), 0.5)
        case ("box_size", .float(let v)): boxSize = min(max(v, 0.08), 0.8)
        case ("box_roundness", .float(let v)): boxRoundness = min(max(v, 0.0), 0.25)
        case ("sphere_radius", .float(let v)): sphereRadius = min(max(v, 0.08), 0.8)
        case ("bulb_power", .float(let v)): bulbPower = min(max(v, 2.0), 16.0)
        case ("bulb_iterations", .float(let v)): bulbIterations = Int(clampingRounded: v, to: 2...10)
        case ("bulb_bailout", .float(let v)): bulbBailout = min(max(v, 1.5), 4.0)
        case ("bulb_wobble", .float(let v)): bulbWobble = min(max(v, 0.0), 3.0)
        case ("menger_iterations", .float(let v)): mengerIterations = Int(clampingRounded: v, to: 1...5)
        case ("menger_size", .float(let v)): mengerSize = min(max(v, 0.3), 1.1)
        case ("menger_hole", .float(let v)): mengerHole = min(max(v, 0.5), 1.4)
        case ("menger_roundness", .float(let v)): mengerRoundness = min(max(v, 0.0), 0.15)
        case ("menger_twist", .float(let v)): mengerTwist = min(max(v, -4.0), 4.0)
        case ("gyroid_radius", .float(let v)): gyroidRadius = min(max(v, 0.2), 1.2)
        case ("gyroid_freq", .float(let v)): gyroidFreq = min(max(v, 2.0), 22.0)
        case ("gyroid_thickness", .float(let v)): gyroidThickness = min(max(v, 0.01), 0.25)
        case ("gyroid_shell", .bool(let b)): gyroidShell = b
        case ("twist_amount", .float(let v)): twistAmount = min(max(v, 0.0), 12.0)
        case ("rib_count", .float(let v)): ribCount = min(max(v, 0.0), 16.0)
        case ("rib_depth", .float(let v)): ribDepth = min(max(v, 0.0), 0.18)
        case ("mesh_blend_mode", .string(let s)):
            if let bm = MeshBlendMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                meshBlendMode = bm
            } else { return }
        case ("mesh_rounding", .float(let v)): meshRounding = min(max(v, -0.15), 0.25)
        case ("mesh_twist", .float(let v)): meshTwist = min(max(v, -6.0), 6.0)
        case ("mesh_gyroid_carve", .float(let v)): meshGyroidCarve = min(max(v, 0.0), 1.0)
        case ("mesh_onion", .float(let v)): meshOnion = min(max(v, 0.0), 0.2)
        case ("pos_x", .float(let v)) where v.isFinite: posX = v
        case ("pos_y", .float(let v)) where v.isFinite: posY = v
        case ("pos_z", .float(let v)) where v.isFinite: posZ = v
        case ("rot_x", .float(let v)) where v.isFinite: rotX = v
        case ("rot_y", .float(let v)) where v.isFinite: rotY = v
        case ("rot_z", .float(let v)) where v.isFinite: rotZ = v
        case ("base_color", .string(let s)): if let c = RGBColor(hex: s) { baseColorHex = c.hex }
        case ("accent_color", .string(let s)): if let c = RGBColor(hex: s) { accentColorHex = c.hex }
        case ("metallic", .float(let v)): metallic = min(max(v, 0), 1)
        case ("roughness", .float(let v)): roughness = min(max(v, 0.04), 1)
        case ("fresnel_glow", .float(let v)): fresnelGlow = min(max(v, 0), 3)
        case ("visible", .bool(let b)): visible = b
        default: return
        }
        stageRevision &+= 1
        dirty = true
        updateStatusBadge()
    }

    // MARK: - Metal Shaders (GPU 3D SDF Voxelizer + Analytic/Volume Raymarcher with Depth Write)

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GPUTriangle {
        float4 a;
        float4 b;
        float4 c;
    };

    struct VoxelizeUniforms {
        uint volumeDim;
        uint triangleCount;
        float domainHalfExtent;
        float pad;
    };

    static inline float dot2(float3 v) { return dot(v, v); }

    // Exact unsigned distance from point p to triangle (a, b, c) (Inigo Quilez)
    static inline float udTriangle(float3 p, float3 a, float3 b, float3 c) {
        float3 ba = b - a; float3 pa = p - a;
        float3 cb = c - b; float3 pb = p - b;
        float3 ac = a - c; float3 pc = p - c;
        float3 nor = cross(ba, ac);

        bool inside = (sign(dot(cross(ba, nor), pa)) +
                       sign(dot(cross(cb, nor), pb)) +
                       sign(dot(cross(ac, nor), pc))) >= 2.0;
        if (inside) {
            return sqrt(dot(nor, pa) * dot(nor, pa) / max(dot2(nor), 1e-12));
        }
        float d1 = dot2(ba * clamp(dot(ba, pa) / max(dot2(ba), 1e-12), 0.0, 1.0) - pa);
        float d2 = dot2(cb * clamp(dot(cb, pb) / max(dot2(cb), 1e-12), 0.0, 1.0) - pb);
        float d3 = dot2(ac * clamp(dot(ac, pc) / max(dot2(ac), 1e-12), 0.0, 1.0) - pc);
        return sqrt(min(min(d1, d2), d3));
    }

    // Van Oosterom & Strackee exact solid angle subtended by triangle (a, b, c) from point p
    static inline float triangleSolidAngle(float3 p, float3 a, float3 b, float3 c) {
        float3 ra = a - p;
        float3 rb = b - p;
        float3 rc = c - p;
        float la = length(ra), lb = length(rb), lc = length(rc);
        float num = dot(ra, cross(rb, rc));
        float den = la * lb * lc + dot(ra, rb) * lc + dot(rb, rc) * la + dot(rc, ra) * lb;
        return 2.0 * atan2(num, den);
    }

    kernel void voxelizeMeshSDFCS(
        device const GPUTriangle* tris [[buffer(0)]],
        constant VoxelizeUniforms& u [[buffer(1)]],
        texture3d<float, access::write> outSDF [[texture(0)]],
        uint3 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.volumeDim || gid.y >= u.volumeDim || gid.z >= u.volumeDim) return;
        float3 uvw = (float3(gid) + 0.5) / float(u.volumeDim);
        float3 p = (uvw * 2.0 - 1.0) * u.domainHalfExtent;

        float minDist = 1e6;
        float winding = 0.0;
        for (uint i = 0; i < u.triangleCount; i++) {
            GPUTriangle tri = tris[i];
            float d = udTriangle(p, tri.a.xyz, tri.b.xyz, tri.c.xyz);
            minDist = min(minDist, d);
            winding += triangleSolidAngle(p, tri.a.xyz, tri.b.xyz, tri.c.xyz);
        }
        // Solid angle sum is ~±4*pi inside a closed mesh, ~0 outside
        float signVal = (abs(winding) > 6.2831853) ? -1.0 : 1.0;
        outSDF.write(float4(minDist * signVal, 0.0, 0.0, 1.0), gid);
    }

    struct RaymarchUniforms {
        float4x4 invViewProj;
        float4x4 viewProj;
        float4x4 invModel;
        float4x4 model;
        float4 cameraPos;      // xyz, w = time
        float4 baseColor;      // rgb, w = metallic
        float4 accentColor;    // rgb, w = roughness
        float4 sceneParamsA;
        float4 sceneParamsB;
        float4 customParams;   // x = rounding, y = twist, z = gyroidCarve, w = onion
        float4 renderParams;   // x = smoothK, y = fresnelGlow, z = scale, w = domainHalfExtent
        uint4 flags;           // x = sceneIndex, y = maxSteps, z = hasCustomSDF, w = meshBlendMode
        uint4 depthFlags;      // x = reverseZ
    };

    struct VSOut {
        float4 position [[position]];
        float2 ndc;
    };

    struct FSOut {
        float4 color [[color(0)]];
        float depth [[depth(any)]];
    };

    vertex VSOut raymarchVS(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        VSOut o;
        o.position = float4(pos[vid], 0.0, 1.0);
        o.ndc = pos[vid];
        return o;
    }

    static inline float smin(float a, float b, float k) {
        float h = max(k - abs(a - b), 0.0) / max(k, 1e-4);
        return min(a, b) - h * h * k * 0.25;
    }

    static inline float smax(float a, float b, float k) {
        return -smin(-a, -b, k);
    }

    static inline float sdBox(float3 p, float3 b) {
        float3 q = abs(p) - b;
        return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0);
    }

    static inline float sdTorus(float3 p, float2 t) {
        float2 q = float2(length(p.xz) - t.x, p.y);
        return length(q) - t.y;
    }

    static inline float2 rot2(float2 p, float a) {
        float c = cos(a), s = sin(a);
        return float2(c * p.x - s * p.y, s * p.x + c * p.y);
    }

    static float2 sampleCustomMeshSDF(float3 p, texture3d<float> customSDF, constant RaymarchUniforms& u) {
        float t = u.cameraPos.w;
        float3 q = p;
        float twist = u.customParams.y;
        if (abs(twist) > 1e-4) {
            q.xz = rot2(q.xz, q.y * twist + t * 0.35);
        }
        float halfExt = max(u.renderParams.w, 0.5);
        float3 uvw = (q / halfExt) * 0.5 + 0.5;
        float3 outsideDist = max(abs(q) - float3(halfExt * 0.96), 0.0);
        float d;
        if (length(outsideDist) > 0.0) {
            float3 clampedUVW = clamp(uvw, 0.02, 0.98);
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float edgeVal = customSDF.sample(s, clampedUVW).r;
            d = length(outsideDist) + max(edgeVal, 0.0);
        } else {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            d = customSDF.sample(s, uvw).r;
        }
        d -= u.customParams.x; // rounding / inflate
        float onion = u.customParams.w;
        if (onion > 0.001) {
            d = abs(d) - onion;
        }
        float carve = u.customParams.z;
        float trap = clamp(length(q) * 0.75, 0.0, 1.0);
        if (carve > 0.001) {
            float gFreq = 7.0 + carve * 6.0;
            float3 gp = q * gFreq + float3(0.0, t * 0.6, 0.0);
            float gy = (abs(dot(sin(gp), cos(gp.zxy))) / gFreq) - (0.08 * (1.0 - carve * 0.7));
            d = smax(d, -gy, 0.04);
            trap = clamp(abs(sin(gp.y)) * 0.85, 0.0, 1.0);
        }
        float stepScale = (abs(twist) > 1.5) ? 0.65 : 0.9;
        return float2(d * stepScale, trap);
    }

    static float2 mapAnalyticScene(float3 p, constant RaymarchUniforms& u) {
        float t = u.cameraPos.w;
        uint scene = u.flags.x;
        float4 A = u.sceneParamsA;
        float4 B = u.sceneParamsB;

        if (scene == 0u) {
            // Metaballs: A = (ballCount, ballRadius, orbitRadius, smoothK)
            int count = clamp(int(round(A.x)), 2, 10);
            float baseRad = A.y;
            float orbitR = A.z;
            float k = A.w;
            float d = 1e5;
            float accent = 0.0;
            for (int i = 0; i < count; i++) {
                float fi = float(i);
                float a = t * (0.7 + fi * 0.17) + fi * (6.2831853 / float(count));
                float rO = orbitR * (0.72 + 0.28 * sin(t * 0.6 + fi * 2.1));
                float3 c = float3(
                    cos(a) * rO,
                    sin(a * 1.3 + fi) * rO * 0.72,
                    sin(a * 0.9 - fi * 0.7) * rO
                );
                float rad = baseRad * (0.85 + 0.22 * sin(fi * 1.9 + t));
                float di = length(p - c) - rad;
                float prev = d;
                d = smin(d, di, k);
                accent += smoothstep(0.3, -0.1, di - prev) * (fi / max(1.0, float(count - 1)));
            }
            return float2(d, clamp(accent * 0.4, 0.0, 1.0));
        } else if (scene == 1u) {
            // Smooth Primitives: A = (torusR, torusThick, boxSize, boxRound), B = (sphereR, smoothK, 0, 0)
            float3 pt = p;
            pt.xy = rot2(pt.xy, t * 0.8);
            pt.yz = rot2(pt.yz, t * 0.5);
            float dTorus = sdTorus(pt, float2(A.x, A.y));
            float3 pb = p - float3(sin(t) * 0.42, cos(t * 0.7) * 0.25, 0.0);
            pb.xz = rot2(pb.xz, -t * 0.6);
            float dBox = sdBox(pb, float3(A.z)) - A.w;
            float dSphere = length(p - float3(-sin(t) * 0.38, sin(t * 0.9) * 0.3, cos(t * 0.6) * 0.25)) - B.x;
            float d = smin(dTorus, dBox, B.y);
            d = smin(d, dSphere, B.y);
            return float2(d, clamp(0.5 + 0.5 * sin(length(p) * 4.0 - t), 0.0, 1.0));
        } else if (scene == 2u) {
            // Mandelbulb: A = (power, iterations, bailout, wobble)
            float3 z = p * 1.15;
            float dr = 1.0;
            float r = 0.0;
            float power = A.x + sin(t * 0.55) * A.w;
            int iters = clamp(int(round(A.y)), 2, 10);
            float bailout = max(A.z, 1.5);
            float trap = 1e5;
            for (int i = 0; i < iters; i++) {
                r = length(z);
                if (r > bailout) break;
                trap = min(trap, r);
                float theta = acos(clamp(z.z / max(r, 1e-5), -1.0, 1.0));
                float phi = atan2(z.y, z.x);
                dr = pow(r, power - 1.0) * power * dr + 1.0;
                float zr = pow(r, power);
                theta *= power;
                phi *= power;
                z = zr * float3(sin(theta) * cos(phi), sin(phi) * sin(theta), cos(theta)) + p * 1.15;
            }
            float d = (0.5 * log(max(r, 1e-4)) * r / max(dr, 1e-4)) / 1.15;
            return float2(d, clamp(1.0 - trap, 0.0, 1.0));
        } else if (scene == 3u) {
            // Menger Sponge: A = (iters, size, holeScale, roundness), B = (twist, 0, 0, 0)
            float3 q = p;
            q.xz = rot2(q.xz, t * 0.35 + q.y * B.x);
            q.xy = rot2(q.xy, t * 0.22);
            float d = sdBox(q, float3(A.y)) - A.w;
            float s = 1.0;
            int iters = clamp(int(round(A.x)), 1, 5);
            for (int m = 0; m < iters; m++) {
                float3 a = fmod(abs(q * s) + 1.0, 2.0) - 1.0;
                s *= 3.0;
                float3 r = abs(1.0 - 3.0 * abs(a));
                float da = max(r.x, r.y);
                float db = max(r.y, r.z);
                float dc = max(r.z, r.x);
                float c = (min(da, min(db, dc)) - A.z) / s;
                d = max(d, c);
            }
            float stepScale = abs(B.x) > 1.0 ? 0.65 : 1.0;
            return float2(d * stepScale, clamp(length(q) * 0.85, 0.0, 1.0));
        } else if (scene == 4u) {
            // Gyroid Sphere: A = (radius, freq, thickness, shellFlag)
            float3 q = p;
            q.xz = rot2(q.xz, t * 0.45);
            float dSphere = length(q) - A.x;
            if (A.w > 0.5) {
                dSphere = abs(dSphere) - max(A.z * 1.5, 0.05);
            }
            float freq = max(A.y, 1.0);
            float3 gp = q * freq + float3(0.0, t * 0.8, 0.0);
            float gyroid = abs(dot(sin(gp), cos(gp.zxy))) / freq - A.z;
            float d = max(dSphere, gyroid);
            return float2(d, clamp(abs(sin(gp.y)) * 0.85, 0.0, 1.0));
        } else {
            // Twisted Torus: A = (torusR, torusThick, twistAmount, ribCount), B = (ribDepth, 0, 0, 0)
            float3 q = p;
            q.xz = rot2(q.xz, t * 0.4);
            float tw = A.z * q.y + t * 0.8;
            q.xz = rot2(q.xz, tw);
            float rib = (A.w > 0.5) ? sin(atan2(q.z, q.x) * round(A.w) + t * 2.0) * B.x : 0.0;
            float d = sdTorus(q, float2(A.x, max(0.02, A.y + rib)));
            float stepScale = 1.0 / (1.0 + A.z * 0.15);
            return float2(d * stepScale, clamp(0.5 + 0.5 * sin(tw), 0.0, 1.0));
        }
    }

    static float2 mapSDF(float3 p, texture3d<float> customSDF, constant RaymarchUniforms& u) {
        bool hasCustom = (u.flags.z != 0u);
        uint scene = u.flags.x;
        if (scene == 6u) {
            if (hasCustom) {
                return sampleCustomMeshSDF(p, customSDF, u);
            }
            // Friendly rounded sphere fallback before a geometry is wired into Custom Mesh SDF
            return float2(length(p) - 0.65, 0.35);
        }
        float2 ana = mapAnalyticScene(p, u);
        if (!hasCustom) {
            return ana;
        }
        float2 meshRes = sampleCustomMeshSDF(p, customSDF, u);
        uint blendMode = u.flags.w;
        float k = u.renderParams.x;
        if (blendMode == 0u) {
            return meshRes;
        } else if (blendMode == 1u) {
            float d = smin(ana.x, meshRes.x, k);
            return float2(d, mix(ana.y, meshRes.y, smoothstep(-0.1, 0.1, ana.x - meshRes.x)));
        } else if (blendMode == 2u) {
            float d = smax(meshRes.x, -ana.x, k);
            return float2(d, max(meshRes.y, ana.y * 0.5));
        } else {
            float d = smax(ana.x, meshRes.x, k);
            return float2(d, mix(ana.y, meshRes.y, 0.5));
        }
    }

    static float3 calcNormal(float3 p, texture3d<float> customSDF, constant RaymarchUniforms& u) {
        const float2 e = float2(0.002, -0.002);
        return normalize(
            e.xyy * mapSDF(p + e.xyy, customSDF, u).x +
            e.yyx * mapSDF(p + e.yyx, customSDF, u).x +
            e.yxy * mapSDF(p + e.yxy, customSDF, u).x +
            e.xxx * mapSDF(p + e.xxx, customSDF, u).x
        );
    }

    fragment FSOut raymarchFS(
        VSOut in [[stage_in]],
        constant RaymarchUniforms& u [[buffer(0)]],
        texture3d<float> customSDF [[texture(0)]]
    ) {
        // Satin's stage camera uses Reverse-Z (near = 1.0, far = 0.0); standalone preview uses standard Z (near = 0.0, far = 1.0).
        // Unprojecting near and mid (z = 0.5) avoids any w == 0 singularity on infinite-far projections while working for both ortho & perspective.
        float zNearNDC = (u.depthFlags.x != 0u) ? 1.0 : 0.0;
        float4 nearH = u.invViewProj * float4(in.ndc, zNearNDC, 1.0);
        float4 midH  = u.invViewProj * float4(in.ndc, 0.5,      1.0);
        float3 nearW = nearH.xyz / (abs(nearH.w) > 1e-6 ? nearH.w : 1e-6);
        float3 midW  = midH.xyz  / (abs(midH.w)  > 1e-6 ? midH.w  : 1e-6);
        float3 roW = nearW;
        float3 rdW = normalize(midW - nearW);

        float3 ro = (u.invModel * float4(roW, 1.0)).xyz;
        float3 rd = normalize((u.invModel * float4(rdW, 0.0)).xyz);

        // Quick bounding sphere test in local space (radius 2.15)
        float b = dot(ro, rd);
        float c = dot(ro, ro) - 2.15 * 2.15;
        float disc = b * b - c;
        if (disc < 0.0) {
            discard_fragment();
        }
        float sq = sqrt(disc);
        float tNear = max(0.0, -b - sq);
        float tFar = -b + sq;
        if (tFar <= 0.0) {
            discard_fragment();
        }

        float t = tNear;
        bool hit = false;
        float trap = 0.0;
        uint steps = u.flags.y;
        for (uint i = 0; i < steps; i++) {
            float3 pos = ro + rd * t;
            float2 res = mapSDF(pos, customSDF, u);
            if (res.x < 0.0014) {
                hit = true;
                trap = res.y;
                break;
            }
            t += max(res.x * 0.85, 0.002);
            if (t > tFar) break;
        }

        if (!hit) {
            discard_fragment();
        }

        float3 hitLocal = ro + rd * t;
        float3 nLocal = calcNormal(hitLocal, customSDF, u);
        float3 hitWorld = (u.model * float4(hitLocal, 1.0)).xyz;
        float3 nWorld = normalize((u.model * float4(nLocal, 0.0)).xyz);
        float3 vDir = normalize(u.cameraPos.xyz - hitWorld);

        float4 clip = u.viewProj * float4(hitWorld, 1.0);
        float depthVal = clamp(clip.z / max(clip.w, 1e-6), 0.0, 1.0);

        float ao = 1.0;
        float aoStep = 0.07;
        for (int i = 1; i <= 3; i++) {
            float d = aoStep * float(i);
            ao -= clamp((d - mapSDF(hitLocal + nLocal * d, customSDF, u).x) * 1.6, 0.0, 0.35);
        }
        ao = clamp(ao, 0.18, 1.0);

        float3 lKey = normalize(float3(0.6, 0.85, 0.55));
        float3 lFill = normalize(float3(-0.7, 0.25, -0.5));
        float3 hKey = normalize(lKey + vDir);
        float ndl1 = max(dot(nWorld, lKey), 0.0);
        float ndl2 = max(dot(nWorld, lFill), 0.0);
        float ndh = max(dot(nWorld, hKey), 0.0);
        float ndv = max(dot(nWorld, vDir), 0.0);

        float rough = clamp(u.accentColor.w, 0.04, 1.0);
        float metal = clamp(u.baseColor.w, 0.0, 1.0);
        float shininess = mix(128.0, 6.0, rough * rough);
        float spec = pow(ndh, shininess) * mix(0.35, 1.2, 1.0 - rough);

        float3 albedo = mix(u.baseColor.rgb, u.accentColor.rgb, trap * 0.55);
        float3 specColor = mix(float3(0.95), albedo, metal);
        float3 ambient = albedo * mix(float3(0.14, 0.16, 0.22), float3(0.30, 0.34, 0.42), nWorld.y * 0.5 + 0.5);
        float3 lit = ambient * ao
            + albedo * (1.0 - metal * 0.65) * (ndl1 * 1.15 + ndl2 * 0.42) * ao
            + specColor * spec * (0.9 + 0.4 * ndl1);

        float fresnel = pow(1.0 - ndv, 3.0) * u.renderParams.y;
        lit += u.accentColor.rgb * fresnel * 0.85;

        FSOut out;
        out.color = float4(lit, 1.0);
        out.depth = depthVal;
        return out;
    }
    """
}
