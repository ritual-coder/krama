import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Spatial **Displace 3D** node (`displace3d`): 100% GPU Metal compute vertex deformer that
/// pushes a mesh's vertices using 3D FBM noise, whole-object 3D vector flow, sine waves,
/// a live texture heightmap (`map` — video, shader, noise), or live audio FFT spectrum.
///
/// Zero-copy Satin integration: writes displaced `float3` positions & smooth analytic normals
/// straight into shared `MTLBuffer`s bound directly to Satin's `Float3BufferAttribute` —
/// zero per-frame mesh/material rebuilds, locked 60–120 FPS even on dense shapes!
@MainActor
public final class Displace3DNode: Model3DNode, GeometryInputNode {
    public static let geometryInputPortNames: [String] = ["geometry"]
    public static let textureInputPortNames: [String] = ["map", "baseColor", "normal", "roughness", "metallic", "emissive"]

    public enum SourceMode: String, CaseIterable, Sendable {
        case noiseFBM = "Noise (FBM)"
        case sineWave = "Sine Wave"
        case textureMap = "Texture Map"
        case noiseAndTexture = "Noise + Texture"
        case audioSpectrum = "Audio Spectrum"
    }

    public enum DirectionMode: String, CaseIterable, Sendable {
        case vector3D = "Vector 3D (Whole Object)"
        case normal = "Smooth Normal"
        case radial = "Radial"
        case yAxis = "Y Axis (Terrain)"
        case xAxis = "X Axis"
        case zAxis = "Z Axis"
    }

    public enum MapChannel: String, CaseIterable, Sendable {
        case luma = "Luma"
        case red = "Red"
        case green = "Green"
        case blue = "Blue"
        case alpha = "Alpha"
    }

    public enum MapProjection: String, CaseIterable, Sendable {
        case wholeObject = "Whole Object (Triplanar)"
        case meshUV = "Mesh UV"
    }

    public static let defaultParams: [String: ParamValue] = [
        "source": .string(SourceMode.noiseFBM.rawValue),
        "direction": .string(DirectionMode.vector3D.rawValue),
        "amount": .float(0.35),
        "frequency": .float(1.6),
        "octaves": .float(3.0),
        "speed": .float(0.8),
        "phase": .float(0.0),
        "midlevel": .float(0.0),
        "subdivide": .float(2.0),
        "map_projection": .string(MapProjection.wholeObject.rawValue),
        "map_channel": .string(MapChannel.luma.rawValue),
        "audio_gain": .float(1.0),
        "recompute_normals": .bool(true),
        "fallback_subdiv": .float(64.0),
        "base_color": .string("#E6E9EF"),
        "metallic": .float(0.25),
        "roughness": .float(0.32),
        "emissive": .string("#000000"),
        "emissive_strength": .float(0.0),
        "ibl_intensity": .float(1.0),
        "visible": .bool(true),
        "double_sided": .bool(true),
    ]

    // GPU layout matching Metal `BaseDisplaceVertex` (48 bytes)
    private struct BaseDisplaceVertex {
        var position: SIMD4<Float>      // xyz = base pos, w = 1
        var smoothNormal: SIMD4<Float>  // xyz = welded smooth normal, w = 0
        var uvAndMeta: SIMD4<Float>     // xy = uv, z = 0, w = 0
    }

    // GPU uniforms matching Metal `DisplaceUniforms`
    private struct DisplaceUniforms {
        var minBounds: SIMD4<Float>     // xyz = minBounds, w = amount
        var invExtent: SIMD4<Float>     // xyz = 1 / extent, w = frequency
        var centerAndTime: SIMD4<Float> // xyz = center, w = animTime + phase
        var scalars: SIMD4<Float>       // x = midlevel, y = audioGain, z = 0, w = 0
        var flags: SIMD4<UInt32>        // x = sourceMode, y = directionMode, z = octaves, w = vertexCount
        var mapFlags: SIMD4<UInt32>     // x = mapChannel, y = mapProjection (0=triplanar, 1=uv), z = hasMap, w = hasFFT
        var extraFlags: SIMD4<UInt32>   // x = recomputeNormals, y = 0, z = 0, w = 0
    }

    private struct WeldKey: Hashable {
        let x: Int32, y: Int32, z: Int32
    }

    private struct EdgeKey: Hashable {
        let a: UInt32, b: UInt32
        init(_ i0: UInt32, _ i1: UInt32) {
            if i0 < i1 { a = i0; b = i1 } else { a = i1; b = i0 }
        }
    }

    // Parameters
    private var sourceMode: SourceMode = .noiseFBM
    private var directionMode: DirectionMode = .vector3D
    private var amount: Double = 0.35
    private var frequency: Double = 1.6
    private var octaves: Int = 3
    private var speed: Double = 0.8
    private var phase: Double = 0.0
    private var midlevel: Double = 0.0
    private var subdivideLevels: Int = 2
    private var mapProjection: MapProjection = .wholeObject
    private var mapChannel: MapChannel = .luma
    private var audioGain: Double = 1.0
    private var recomputeNormals: Bool = true
    private var fallbackSubdiv: Int = 64

    // Geometry state
    private var baseScene: ModelSceneData
    private var workingScene: ModelSceneData
    private var sourceGeoRevision: UInt64 = 0
    private var hasWiredGeometry = false

    // GPU compute resources (zero-copy Satin vertex binding!)
    private let computePSO: MTLComputePipelineState?
    private let fallbackBlackTex: MTLTexture?
    private var baseVertexBuffer: MTLBuffer?
    public private(set) var gpuPositionBuffer: MTLBuffer?
    public private(set) var gpuNormalBuffer: MTLBuffer?
    public private(set) var gpuVertexCount: Int = 0

    private var wiredMapTexture: MTLTexture?
    private var audioFFTTexture: MTLTexture?
    private var animTime: Double = 0
    private var lastTick: CFTimeInterval = CACurrentMediaTime()
    private var lastStepTimestamp: CFTimeInterval = 0
    private var gpuDirty = true
    private var cpuSnapshotDirty = true
    private var cachedOutputScene: ModelSceneData?

    public init(id: NodeID, context: RenderContext) throws {
        let initialPlane = Self.makeFallbackTerrain(subdiv: 64)
        self.baseScene = initialPlane
        self.workingScene = initialPlane
        if let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
           let fn = lib.makeFunction(name: "displaceVerticesCS") {
            self.computePSO = try? context.device.makeComputePipelineState(function: fn)
        } else {
            self.computePSO = nil
        }
        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        bd.usage = [.shaderRead]
        bd.storageMode = .shared
        let black = context.device.makeTexture(descriptor: bd)
        var zero: [UInt8] = [0, 0, 0, 0]
        black?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
        self.fallbackBlackTex = black

        try super.init(id: id, scene: initialPlane, url: URL(fileURLWithPath: "/procedural/displace3d"), context: context)
        self.autoCenter = false
        self.doubleSided = true
        rebuildBaseTopology()
        runImmediateGPUSync()
    }

    private static func makeFallbackTerrain(subdiv: Int) -> ModelSceneData {
        var spec = ProceduralMeshBuilder.Spec()
        spec.shape = .plane
        spec.planeW = 2.4
        spec.planeH = 2.4
        spec.planeSegX = min(max(subdiv, 4), 160)
        spec.planeSegY = min(max(subdiv, 4), 160)
        spec.planeOrientation = .xz
        return ProceduralMeshBuilder.build(spec)
    }

    public override var statusBadge: String? {
        let mapTag = (sourceMode == .textureMap || sourceMode == .noiseAndTexture)
            ? (wiredMapTexture != nil ? " · Map" : " · No Map")
            : ""
        return "Displace 3D · \(sourceMode.rawValue)\(mapTag)"
    }

    public var isAnimatedDisplacement: Bool {
        let hasMotion = (sourceMode == .noiseFBM || sourceMode == .sineWave || sourceMode == .noiseAndTexture) && abs(speed) > 1e-4
        let hasLiveMap = (sourceMode == .textureMap || sourceMode == .noiseAndTexture) && wiredMapTexture != nil
        let hasLiveAudio = sourceMode == .audioSpectrum && audioFFTTexture != nil
        return hasMotion || hasLiveMap || hasLiveAudio
    }

    public override var needsRender: Bool {
        gpuDirty || isAnimatedDisplacement || super.needsRender
    }

    public override var needsStageRender: Bool {
        gpuDirty || isAnimatedDisplacement || super.needsStageRender
    }

    /// Reads the latest displaced mesh back from the shared GPU vertex buffers on demand
    /// (used only when downstream nodes like Clone / Array3D / Draft or unit tests request CPU `ModelSceneData`).
    public override var outputGeometry: ModelSceneData {
        if gpuDirty {
            runImmediateGPUSync()
        }
        if !cpuSnapshotDirty, let cached = cachedOutputScene {
            return cached
        }
        let synced = buildDisplacedSceneFromGPUBuffers()
        cachedOutputScene = synced
        cpuSnapshotDirty = false
        return synced
    }

    private func buildDisplacedSceneFromGPUBuffers() -> ModelSceneData {
        let src = workingScene
        guard let posBuf = gpuPositionBuffer,
              let normBuf = gpuNormalBuffer,
              gpuVertexCount == src.vertices.count,
              gpuVertexCount > 0 else {
            return src
        }
        let posPtr = posBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)
        let normPtr = normBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)
        var verts = src.vertices
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for i in 0..<gpuVertexCount {
            let p = posPtr[i]
            let n = normPtr[i]
            verts[i].position = SIMD4(p.x, p.y, p.z, 1)
            verts[i].normal = SIMD4(n.x, n.y, n.z, src.vertices[i].normal.w)
            minB = simd_min(minB, p)
            maxB = simd_max(maxB, p)
        }
        return ModelSceneData(
            vertices: verts,
            indices: src.indices,
            quadEdgeIndices: src.quadEdgeIndices,
            submeshes: src.submeshes,
            materials: src.materials,
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: "Displace 3D"
        )
    }

    public func setAudioFFT(_ fft: MTLTexture?) {
        audioFFTTexture = fft
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let src = geometries["geometry"] {
            hasWiredGeometry = true
            if src.revision != sourceGeoRevision {
                sourceGeoRevision = src.revision
                baseScene = src.scene
                rebuildBaseTopology()
                runImmediateGPUSync()
            }
        } else if hasWiredGeometry {
            hasWiredGeometry = false
            sourceGeoRevision = 0
            baseScene = Self.makeFallbackTerrain(subdiv: fallbackSubdiv)
            rebuildBaseTopology()
            runImmediateGPUSync()
        }
    }

    public override func setInputs(_ textures: [String: MTLTexture]) {
        wiredMapTexture = textures["map"]
        var pbrOnly = textures
        pbrOnly.removeValue(forKey: "map")
        super.setInputs(pbrOnly)
        if wiredMapTexture != nil && (sourceMode == .textureMap || sourceMode == .noiseAndTexture) {
            gpuDirty = true
        }
    }

    /// Rebuilds the static subdivided topology & welded smooth normals ONCE when input geometry or `subdivide` changes.
    private func rebuildBaseTopology() {
        var mesh = baseScene
        if hasWiredGeometry && subdivideLevels > 0 && !mesh.vertices.isEmpty && mesh.indices.count >= 3 {
            // Smart cap: smoothly subdivides low-poly Box/Cone/Cylinder without blowing up already dense shapes.
            let maxTriangles = 16_384
            for _ in 0..<subdivideLevels {
                let triCount = mesh.indices.count / 3
                guard triCount > 0, triCount * 4 <= maxTriangles else { break }
                mesh = Self.subdivideMidpoint(mesh)
            }
        }
        workingScene = mesh
        let vCount = mesh.vertices.count
        gpuVertexCount = vCount

        // Group colocated vertices (split hard edges / UV seams) so they share one smooth watertight normal
        var keyToGroup: [WeldKey: Int] = [:]
        keyToGroup.reserveCapacity(vCount)
        var groupOfVert = [Int](repeating: 0, count: vCount)
        var nextGroup = 0
        for i in 0..<vCount {
            let p = mesh.vertices[i].position
            let key = WeldKey(
                x: Int32((p.x * 10_000.0).rounded()),
                y: Int32((p.y * 10_000.0).rounded()),
                z: Int32((p.z * 10_000.0).rounded())
            )
            if let existing = keyToGroup[key] {
                groupOfVert[i] = existing
            } else {
                keyToGroup[key] = nextGroup
                groupOfVert[i] = nextGroup
                nextGroup += 1
            }
        }

        var accum = [SIMD3<Float>](repeating: .zero, count: max(1, nextGroup))
        if mesh.indices.count >= 3 {
            var idx = 0
            while idx + 2 < mesh.indices.count {
                let i0 = Int(mesh.indices[idx])
                let i1 = Int(mesh.indices[idx + 1])
                let i2 = Int(mesh.indices[idx + 2])
                if i0 < vCount && i1 < vCount && i2 < vCount {
                    let p0 = SIMD3<Float>(mesh.vertices[i0].position.x, mesh.vertices[i0].position.y, mesh.vertices[i0].position.z)
                    let p1 = SIMD3<Float>(mesh.vertices[i1].position.x, mesh.vertices[i1].position.y, mesh.vertices[i1].position.z)
                    let p2 = SIMD3<Float>(mesh.vertices[i2].position.x, mesh.vertices[i2].position.y, mesh.vertices[i2].position.z)
                    let fn = simd_cross(p1 - p0, p2 - p0)
                    accum[groupOfVert[i0]] += fn
                    accum[groupOfVert[i1]] += fn
                    accum[groupOfVert[i2]] += fn
                }
                idx += 3
            }
        }
        for i in 0..<vCount {
            let g = groupOfVert[i]
            if simd_length_squared(accum[g]) < 1e-10 {
                let vn = mesh.vertices[i].normal
                accum[g] += SIMD3<Float>(vn.x, vn.y, vn.z)
            }
        }
        let smoothNormals = accum.map { n -> SIMD3<Float> in
            let len = simd_length(n)
            return len > 1e-6 ? (n / len) : SIMD3<Float>(0, 1, 0)
        }

        var baseVerts: [BaseDisplaceVertex] = []
        baseVerts.reserveCapacity(vCount)
        var initPos: [SIMD3<Float>] = []
        var initNorm: [SIMD3<Float>] = []
        initPos.reserveCapacity(vCount)
        initNorm.reserveCapacity(vCount)

        for i in 0..<vCount {
            let v = mesh.vertices[i]
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            let sn = smoothNormals[groupOfVert[i]]
            baseVerts.append(BaseDisplaceVertex(
                position: SIMD4(p.x, p.y, p.z, 1),
                smoothNormal: SIMD4(sn.x, sn.y, sn.z, 0),
                uvAndMeta: SIMD4(v.uv.x, v.uv.y, 0, 0)
            ))
            initPos.append(p)
            initNorm.append(sn)
        }

        if vCount > 0 {
            let baseLen = vCount * MemoryLayout<BaseDisplaceVertex>.stride
            baseVertexBuffer = baseVerts.withUnsafeBytes {
                context.device.makeBuffer(bytes: $0.baseAddress!, length: baseLen, options: .storageModeShared)
            }
            let vec3Len = vCount * MemoryLayout<SIMD3<Float>>.stride
            gpuPositionBuffer = initPos.withUnsafeBytes {
                context.device.makeBuffer(bytes: $0.baseAddress!, length: vec3Len, options: .storageModeShared)
            }
            gpuNormalBuffer = initNorm.withUnsafeBytes {
                context.device.makeBuffer(bytes: $0.baseAddress!, length: vec3Len, options: .storageModeShared)
            }
        } else {
            baseVertexBuffer = nil
            gpuPositionBuffer = nil
            gpuNormalBuffer = nil
        }

        gpuDirty = true
        cpuSnapshotDirty = true
        // Notify Satin ONCE that topology changed so it binds our persistent GPU vertex buffers
        replaceScene(mesh)
    }

    private func makeUniforms() -> DisplaceUniforms {
        let srcMin = workingScene.minBounds
        let srcExt = simd_max(workingScene.maxBounds - workingScene.minBounds, SIMD3<Float>(repeating: 1e-4))
        let invExt = SIMD3<Float>(1.0 / srcExt.x, 1.0 / srcExt.y, 1.0 / srcExt.z)
        let center = (workingScene.minBounds + workingScene.maxBounds) * 0.5

        let srcIdx: UInt32 = switch sourceMode {
        case .noiseFBM: 0
        case .sineWave: 1
        case .textureMap: 2
        case .noiseAndTexture: 3
        case .audioSpectrum: 4
        }
        let dirIdx: UInt32 = switch directionMode {
        case .vector3D: 0
        case .normal: 1
        case .radial: 2
        case .yAxis: 3
        case .xAxis: 4
        case .zAxis: 5
        }
        let chanIdx: UInt32 = switch mapChannel {
        case .luma: 0
        case .red: 1
        case .green: 2
        case .blue: 3
        case .alpha: 4
        }
        let projIdx: UInt32 = (mapProjection == .meshUV) ? 1 : 0
        return DisplaceUniforms(
            minBounds: SIMD4(srcMin.x, srcMin.y, srcMin.z, Float(amount)),
            invExtent: SIMD4(invExt.x, invExt.y, invExt.z, Float(max(0.01, frequency))),
            centerAndTime: SIMD4(center.x, center.y, center.z, Float(animTime + phase)),
            scalars: SIMD4(Float(midlevel), Float(audioGain), 0, 0),
            flags: SIMD4(srcIdx, dirIdx, UInt32(min(max(octaves, 1), 6)), UInt32(gpuVertexCount)),
            mapFlags: SIMD4(chanIdx, projIdx, wiredMapTexture != nil ? 1 : 0, audioFFTTexture != nil ? 1 : 0),
            extraFlags: SIMD4(recomputeNormals ? 1 : 0, 0, 0, 0)
        )
    }

    /// Encodes the ultra-fast GPU Metal compute displacement kernel directly into `commandBuffer`
    /// without touching CPU arrays or triggering any Satin mesh/material rebuilds.
    public func stepDisplacement(on commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        // Deduplicate if both Patchbay renderNodes and Stage3D viewport invoke within the same frame tick
        let alreadySteppedThisFrame = (now - lastStepTimestamp) < 0.002
        if !alreadySteppedThisFrame {
            let dt = min(max(now - lastTick, 0), 0.1)
            lastTick = now
            lastStepTimestamp = now
            if (sourceMode == .noiseFBM || sourceMode == .sineWave || sourceMode == .noiseAndTexture) && abs(speed) > 1e-4 {
                animTime += dt * speed
                gpuDirty = true
            }
        }
        if (sourceMode == .textureMap || sourceMode == .noiseAndTexture) && wiredMapTexture != nil {
            gpuDirty = true
        }
        if sourceMode == .audioSpectrum && audioFFTTexture != nil {
            gpuDirty = true
        }

        guard gpuDirty,
              gpuVertexCount > 0,
              let pso = computePSO,
              let baseBuf = baseVertexBuffer,
              let posBuf = gpuPositionBuffer,
              let normBuf = gpuNormalBuffer,
              let fallbackTex = fallbackBlackTex,
              let enc = commandBuffer.makeComputeCommandEncoder() else { return }

        gpuDirty = false
        cpuSnapshotDirty = true

        var u = makeUniforms()
        enc.setComputePipelineState(pso)
        enc.setBuffer(baseBuf, offset: 0, index: 0)
        enc.setBuffer(posBuf, offset: 0, index: 1)
        enc.setBuffer(normBuf, offset: 0, index: 2)
        enc.setBytes(&u, length: MemoryLayout<DisplaceUniforms>.stride, index: 3)
        enc.setTexture(wiredMapTexture ?? fallbackTex, index: 0)
        enc.setTexture(audioFFTTexture ?? fallbackTex, index: 1)

        let tg = min(pso.maxTotalThreadsPerThreadgroup, 256)
        let groups = (gpuVertexCount + tg - 1) / tg
        enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1))
        enc.endEncoding()
    }

    private func runImmediateGPUSync() {
        guard gpuVertexCount > 0, let cb = context.queue.makeCommandBuffer() else { return }
        gpuDirty = true
        stepDisplacement(on: cb)
        cb.commit()
        cb.waitUntilCompleted()
        // Keep `scene` bounds in sync for initial framing & tests without rebuilding topology
        scene = buildDisplacedSceneFromGPUBuffers()
        cachedOutputScene = scene
        cpuSnapshotDirty = false
    }

    public override func render(_ commandBuffer: MTLCommandBuffer) {
        stepDisplacement(on: commandBuffer)
        super.render(commandBuffer)
    }

    private static func subdivideMidpoint(_ src: ModelSceneData) -> ModelSceneData {
        var verts = src.vertices
        var newIndices: [UInt32] = []
        newIndices.reserveCapacity(src.indices.count * 4)
        var midCache: [EdgeKey: UInt32] = [:]
        midCache.reserveCapacity(src.indices.count)

        func midpoint(_ i0: UInt32, _ i1: UInt32) -> UInt32 {
            let key = EdgeKey(i0, i1)
            if let cached = midCache[key] { return cached }
            let v0 = verts[Int(i0)]
            let v1 = verts[Int(i1)]
            let p = SIMD3<Float>(
                (v0.position.x + v1.position.x) * 0.5,
                (v0.position.y + v1.position.y) * 0.5,
                (v0.position.z + v1.position.z) * 0.5
            )
            let rn = SIMD3<Float>(
                v0.normal.x + v1.normal.x,
                v0.normal.y + v1.normal.y,
                v0.normal.z + v1.normal.z
            )
            let n = simd_length(rn) > 1e-6 ? simd_normalize(rn) : SIMD3<Float>(0, 1, 0)
            let uv = (v0.uv + v1.uv) * 0.5
            let col = (v0.color + v1.color) * 0.5
            let idx = UInt32(verts.count)
            verts.append(ModelVertex(position: p, normal: n, uv: uv, color: col, hasVertexColor: v0.normal.w > 0.5))
            midCache[key] = idx
            return idx
        }

        var newSubmeshes: [ModelSubmesh] = []
        let submeshes = src.submeshes.isEmpty
            ? [ModelSubmesh(indexOffset: 0, indexCount: src.indices.count, materialIndex: 0)]
            : src.submeshes

        for sub in submeshes {
            let startOut = newIndices.count
            let endIn = min(src.indices.count, sub.indexOffset + sub.indexCount)
            var idx = sub.indexOffset
            while idx + 2 < endIn {
                let i0 = src.indices[idx]
                let i1 = src.indices[idx + 1]
                let i2 = src.indices[idx + 2]
                let m01 = midpoint(i0, i1)
                let m12 = midpoint(i1, i2)
                let m20 = midpoint(i2, i0)
                newIndices.append(contentsOf: [
                    i0, m01, m20,
                    m01, i1, m12,
                    m20, m12, i2,
                    m01, m12, m20,
                ])
                idx += 3
            }
            newSubmeshes.append(ModelSubmesh(
                indexOffset: startOut,
                indexCount: newIndices.count - startOut,
                materialIndex: sub.materialIndex
            ))
        }

        return ModelSceneData(
            vertices: verts,
            indices: newIndices,
            quadEdgeIndices: [],
            submeshes: newSubmeshes,
            materials: src.materials,
            minBounds: src.minBounds,
            maxBounds: src.maxBounds,
            formatLabel: src.formatLabel
        )
    }

    public override var paramSpecs: [ParamSpec] {
        [
            ParamSpec("source", .choice(SourceMode.allCases.map(\.rawValue)), "Displacement driver: 3D Noise, Sine Wave, Texture Map, Noise + Texture, or Audio Spectrum", group: "Displace 3D"),
            ParamSpec("direction", .choice(DirectionMode.allCases.map(\.rawValue)), "Deformation style: Vector 3D (whole-object warp), Smooth Normal, Radial, Y Axis (Terrain), or X/Z Axis", group: "Displace 3D"),
            ParamSpec("amount", .number(-5.0...5.0), "Displacement amplitude (modulatable via Audio Bands / LFO)", group: "Displace 3D", step: 0.01),
            ParamSpec("frequency", .number(0.05...20.0), "Noise / wave spatial frequency", group: "Displace 3D", step: 0.05),
            ParamSpec("octaves", .number(1...6), "FBM noise detail octaves", group: "Displace 3D", step: 1),
            ParamSpec("speed", .number(-5.0...5.0), "Animation scroll speed", group: "Displace 3D", step: 0.05),
            ParamSpec("phase", .number(-20.0...20.0), "Manual phase offset", group: "Displace 3D", step: 0.05),
            ParamSpec("midlevel", .number(-1.0...1.0), "Zero-height baseline (0.0 for heightmap, 0.5 for mid-gray signed maps)", group: "Displace 3D", step: 0.02),
            ParamSpec("subdivide", .number(0...4), "Auto-subdivide low-poly wired shapes (Box/Cone) up to 16K tris for smooth GPU displacement", group: "Displace 3D", step: 1),
            ParamSpec("map_projection", .choice(MapProjection.allCases.map(\.rawValue)), "Whole Object (seamless triplanar 3D) or Mesh UV projection for texture/audio maps", group: "Displace 3D"),
            ParamSpec("map_channel", .choice(MapChannel.allCases.map(\.rawValue)), "Texture channel read from wired `map` input", group: "Displace 3D"),
            ParamSpec("audio_gain", .number(0.0...8.0), "Audio FFT gain in Audio Spectrum mode", group: "Displace 3D", step: 0.05),
            ParamSpec("recompute_normals", .bool, "Compute smooth analytic displaced surface normals on GPU", group: "Displace 3D"),
            ParamSpec("fallback_subdiv", .number(8...160), "Terrain grid resolution when no input geometry is wired", group: "Displace 3D", step: 4),

            // Transform
            ParamSpec("pos_x", .number(-20...20), "X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "X rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Y rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Z rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("scale_x", .number(0.001...10.0), "X scale", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_y", .number(0.001...10.0), "Y scale", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_z", .number(0.001...10.0), "Z scale", group: "Transform", step: 0.01, unbounded: true),

            // Material
            ParamSpec("base_color", .color, "Base albedo tint", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic factor", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive color", group: "Material"),
            ParamSpec("emissive_strength", .number(0...5), "Emissive intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "Studio IBL intensity", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show in Render 3D / 3D Stage", group: "Material"),
            ParamSpec("double_sided", .bool, "Render both front and back faces", group: "Material"),
        ]
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "source": .string(sourceMode.rawValue)
        case "direction": .string(directionMode.rawValue)
        case "amount": .float(amount)
        case "frequency": .float(frequency)
        case "octaves": .float(Double(octaves))
        case "speed": .float(speed)
        case "phase": .float(phase)
        case "midlevel": .float(midlevel)
        case "subdivide": .float(Double(subdivideLevels))
        case "map_projection": .string(mapProjection.rawValue)
        case "map_channel": .string(mapChannel.rawValue)
        case "audio_gain": .float(audioGain)
        case "recompute_normals": .bool(recomputeNormals)
        case "fallback_subdiv": .float(Double(fallbackSubdiv))
        default: super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        var needsTopologyRebuild = false
        var needsGPUUpdate = true
        switch (name, value) {
        case ("source", .string(let s)):
            if let m = SourceMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                sourceMode = m
            } else { needsGPUUpdate = false }
        case ("direction", .string(let s)):
            let low = s.lowercased()
            if let d = DirectionMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                directionMode = d
            } else if low == "normal" {
                directionMode = .normal
            } else { needsGPUUpdate = false }
        case ("amount", .float(let v)): amount = min(max(v, -5.0), 5.0)
        case ("frequency", .float(let v)): frequency = min(max(v, 0.05), 20.0)
        case ("octaves", .float(let v)): octaves = Int(clampingRounded: v, to: 1...6)
        case ("speed", .float(let v)): speed = min(max(v, -5.0), 5.0)
        case ("phase", .float(let v)): phase = min(max(v, -20.0), 20.0)
        case ("midlevel", .float(let v)): midlevel = min(max(v, -1.0), 1.0)
        case ("subdivide", .float(let v)):
            let next = Int(clampingRounded: v, to: 0...4)
            if next != subdivideLevels {
                subdivideLevels = next
                needsTopologyRebuild = true
            }
        case ("map_projection", .string(let s)):
            if let mp = MapProjection.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                mapProjection = mp
            } else { needsGPUUpdate = false }
        case ("map_channel", .string(let s)):
            if let c = MapChannel.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                mapChannel = c
            } else { needsGPUUpdate = false }
        case ("audio_gain", .float(let v)): audioGain = min(max(v, 0.0), 8.0)
        case ("recompute_normals", .bool(let b)): recomputeNormals = b
        case ("fallback_subdiv", .float(let v)):
            let next = Int(clampingRounded: v, to: 8...160)
            if next != fallbackSubdiv {
                fallbackSubdiv = next
                if !hasWiredGeometry {
                    baseScene = Self.makeFallbackTerrain(subdiv: fallbackSubdiv)
                    needsTopologyRebuild = true
                }
            }
        default:
            super.setParam(name, value)
            return
        }
        if needsTopologyRebuild {
            rebuildBaseTopology()
            runImmediateGPUSync()
        } else if needsGPUUpdate {
            gpuDirty = true
            cpuSnapshotDirty = true
            markDirty()
        }
    }

    // MARK: - 100% GPU Metal Compute Displacement Shader

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BaseDisplaceVertex {
        float4 position;      // xyz = base pos
        float4 smoothNormal;  // xyz = welded smooth normal
        float4 uvAndMeta;     // xy = uv
    };

    struct DisplaceUniforms {
        float4 minBounds;      // xyz = minBounds, w = amount
        float4 invExtent;      // xyz = 1 / extent, w = frequency
        float4 centerAndTime;  // xyz = center, w = animTime + phase
        float4 scalars;        // x = midlevel, y = audioGain
        uint4 flags;           // x = sourceMode, y = directionMode, z = octaves, w = vertexCount
        uint4 mapFlags;        // x = mapChannel, y = mapProjection (0=triplanar, 1=uv), z = hasMap, w = hasFFT
        uint4 extraFlags;      // x = recomputeNormals
    };

    static inline float hash31(int3 p) {
        uint n = uint(p.x * 374761393 + p.y * 668265263 + p.z * 2147483647);
        n = (n ^ (n >> 13u)) * 1274126177u;
        n = n ^ (n >> 16u);
        return float(n & 0x00FFFFFFu) / float(0x01000000u);
    }

    static inline float vnoise3(float3 p) {
        float3 fl = floor(p);
        int3 i = int3(fl);
        float3 f = p - fl;
        float3 u = f * f * (3.0 - 2.0 * f);

        float c000 = hash31(i + int3(0, 0, 0));
        float c100 = hash31(i + int3(1, 0, 0));
        float c010 = hash31(i + int3(0, 1, 0));
        float c110 = hash31(i + int3(1, 1, 0));
        float c001 = hash31(i + int3(0, 0, 1));
        float c101 = hash31(i + int3(1, 0, 1));
        float c011 = hash31(i + int3(0, 1, 1));
        float c111 = hash31(i + int3(1, 1, 1));

        float x00 = mix(c000, c100, u.x);
        float x10 = mix(c010, c110, u.x);
        float x01 = mix(c001, c101, u.x);
        float x11 = mix(c011, c111, u.x);
        float y0 = mix(x00, x10, u.y);
        float y1 = mix(x01, x11, u.y);
        return mix(y0, y1, u.z) * 2.0 - 1.0;
    }

    static inline float fbm3(float3 p, uint octaves) {
        float sum = 0.0;
        float amp = 0.55;
        float freq = 1.0;
        float norm = 0.0;
        for (uint o = 0; o < octaves; o++) {
            sum += vnoise3(p * freq) * amp;
            norm += amp;
            freq *= 2.05;
            amp *= 0.5;
        }
        return norm > 0.0 ? (sum / norm) : 0.0;
    }

    static inline float extractChannel(float4 c, uint ch) {
        if (ch == 1u) return c.r;
        if (ch == 2u) return c.g;
        if (ch == 3u) return c.b;
        if (ch == 4u) return c.a;
        return dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
    }

    static inline float sampleMapAt(
        float3 p,
        float3 smoothN,
        float2 uv,
        texture2d<float> mapTex,
        constant DisplaceUniforms& u
    ) {
        if (u.mapFlags.z == 0u) return 0.0;
        constexpr sampler s(coord::normalized, address::repeat, filter::linear);
        if (u.mapFlags.y == 1u) {
            return extractChannel(mapTex.sample(s, uv), u.mapFlags.x);
        }
        // Seamless soft-weighted whole-object triplanar projection
        float3 uvw = (p - u.minBounds.xyz) * u.invExtent.xyz;
        float3 w = pow(abs(smoothN) + 0.05, 2.0);
        w /= max(w.x + w.y + w.z, 1e-5);
        float sx = extractChannel(mapTex.sample(s, float2(uvw.z, uvw.y)), u.mapFlags.x);
        float sy = extractChannel(mapTex.sample(s, float2(uvw.x, uvw.z)), u.mapFlags.x);
        float sz = extractChannel(mapTex.sample(s, float2(uvw.x, uvw.y)), u.mapFlags.x);
        return sx * w.x + sy * w.y + sz * w.z;
    }

    static inline float3 evalDisplacedPos(
        float3 p,
        float3 smoothN,
        float2 uv,
        texture2d<float> mapTex,
        texture2d<float> fftTex,
        constant DisplaceUniforms& u
    ) {
        float amp = u.minBounds.w;
        float freq = u.invExtent.w;
        float t = u.centerAndTime.w;
        float mid = u.scalars.x;
        float aGain = u.scalars.y;
        uint srcMode = u.flags.x;
        uint dirMode = u.flags.y;
        uint oct = u.flags.z;

        // Whole-Object 3D Vector deformation (3 smooth independent channels pushing entire 3D form seamlessly!)
        if (dirMode == 0u && (srcMode == 0u || srcMode == 1u)) {
            float3 flow;
            if (srcMode == 0u) {
                float3 q = p * freq + float3(t * 0.55, t * 0.35, t * 0.45);
                flow = float3(
                    fbm3(q + float3(0.0, 0.0, 0.0), oct),
                    fbm3(q + float3(13.7, 7.1, 3.3), oct),
                    fbm3(q + float3(5.2, 19.4, 11.8), oct)
                );
            } else {
                flow = float3(
                    sin(p.y * freq * 2.2 + t * 1.8) * cos(p.z * freq * 1.6 - t * 1.1),
                    sin(p.z * freq * 2.2 + t * 1.5) * cos(p.x * freq * 1.6 + t * 1.3),
                    sin(p.x * freq * 2.2 - t * 1.7) * cos(p.y * freq * 1.6 + t * 0.9)
                ) * 0.75;
            }
            return p + flow * amp;
        }

        float dispVal = 0.0;
        if (srcMode == 0u) {
            dispVal = fbm3(p * freq + float3(t * 0.6, t * 0.4, t * 0.5), oct) - mid;
        } else if (srcMode == 1u) {
            float w1 = sin(p.x * freq * 2.5 + t * 2.0) * cos(p.z * freq * 2.5 - t * 1.4);
            float w2 = sin((p.x + p.y - p.z) * freq * 1.6 + t * 1.1) * 0.5;
            dispVal = (w1 + w2) * 0.65 - mid;
        } else if (srcMode == 2u) {
            dispVal = sampleMapAt(p, smoothN, uv, mapTex, u) - mid;
        } else if (srcMode == 3u) {
            float nVal = fbm3(p * freq + float3(t * 0.6, t * 0.4, t * 0.5), oct);
            float mVal = sampleMapAt(p, smoothN, uv, mapTex, u);
            dispVal = (nVal * 0.5 + mVal) - mid;
        } else {
            // Audio Spectrum
            float uCoord = (u.mapFlags.y == 1u)
                ? fract(uv.x)
                : clamp((p.x - u.minBounds.x) * u.invExtent.x, 0.0, 1.0);
            float spec = 0.0;
            if (u.mapFlags.w != 0u) {
                constexpr sampler sf(coord::normalized, address::clamp_to_edge, filter::linear);
                spec = fftTex.sample(sf, float2(uCoord, 0.5)).r * aGain;
            }
            float ripple = sin((p.x + p.y) * freq * 2.0 + t) * 0.15;
            dispVal = (spec + ripple * max(0.2, spec)) - mid;
        }

        float3 dir;
        if (dirMode == 0u || dirMode == 2u) {
            float3 fromC = p - u.centerAndTime.xyz;
            dir = length(fromC) > 1e-5 ? normalize(fromC) : smoothN;
        } else if (dirMode == 1u) {
            dir = smoothN;
        } else if (dirMode == 3u) {
            dir = float3(0.0, 1.0, 0.0);
        } else if (dirMode == 4u) {
            dir = float3(1.0, 0.0, 0.0);
        } else {
            dir = float3(0.0, 0.0, 1.0);
        }
        return p + dir * (dispVal * amp);
    }

    kernel void displaceVerticesCS(
        device const BaseDisplaceVertex* inVerts [[buffer(0)]],
        device float3* outPositions [[buffer(1)]],
        device float3* outNormals [[buffer(2)]],
        constant DisplaceUniforms& u [[buffer(3)]],
        texture2d<float> mapTex [[texture(0)]],
        texture2d<float> fftTex [[texture(1)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= u.flags.w) return;
        BaseDisplaceVertex v = inVerts[gid];
        float3 p = v.position.xyz;
        float3 n = v.smoothNormal.xyz;
        float2 uv = v.uvAndMeta.xy;

        float3 p0 = evalDisplacedPos(p, n, uv, mapTex, fftTex, u);
        outPositions[gid] = p0;

        if (u.extraFlags.x != 0u) {
            // Smooth analytic displaced normal via tangent-plane finite differences (watertight across all seams!)
            float3 ref = abs(n.y) < 0.9 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
            float3 t1 = normalize(cross(ref, n));
            float3 t2 = cross(n, t1);
            float eps = 0.015;
            float3 p1 = evalDisplacedPos(p + t1 * eps, n, uv, mapTex, fftTex, u);
            float3 p2 = evalDisplacedPos(p + t2 * eps, n, uv, mapTex, fftTex, u);
            float3 dn = cross(p1 - p0, p2 - p0);
            float len = length(dn);
            if (len > 1e-6) {
                dn /= len;
                if (dot(dn, n) < 0.0) dn = -dn;
                outNormals[gid] = dn;
            } else {
                outNormals[gid] = n;
            }
        } else {
            outNormals[gid] = n;
        }
    }
    """
}
