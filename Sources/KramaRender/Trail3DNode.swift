import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Spatial **Trail / Tube 3D** node (`trail3d`): generates live, GPU-accelerated 3D ribbons
/// or tubes following:
/// - a wired `Particles 3D` node (reads live GPU `particleBuffer` directly on GPU with
///   automatic live-particle tracking and clean respawn resets — zero teleport streaks!),
/// - a wired moving object's transform (`Follow Geometry`),
/// - a modulatable 3D point (`Follow Point`),
/// - an autonomous 3D harmonic `Lissajous` light curve, or
/// - a procedural `Sweep / Revolve` sculptural tube.
///
/// Zero-copy Satin integration: writes tube/ribbon vertices & smooth normals directly into
/// persistent shared `MTLBuffer`s bound to Satin's `Float3BufferAttribute` (zero per-frame
/// mesh/material rebuilds!).
@MainActor
public final class Trail3DNode: Model3DNode, GeometryInputNode {
    public static let geometryInputPortNames: [String] = ["target"]

    public enum TrailMode: String, CaseIterable, Sendable {
        case lissajous = "Lissajous"
        case followPoint = "Follow Point"
        case followGeometry = "Follow Geometry"
        case pointTrails = "Point Trails"
        case sweepRevolve = "Sweep / Revolve"
    }

    public enum CrossSectionStyle: String, CaseIterable, Sendable {
        case tube = "Tube"
        case ribbon = "Ribbon"
        case starTube = "Star Tube"
    }

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string(TrailMode.lissajous.rawValue),
        "style": .string(CrossSectionStyle.tube.rawValue),
        "all_particles": .bool(true),
        "length": .float(32.0),
        "head_width": .float(0.045),
        "tail_width": .float(0.003),
        "radial_segments": .float(6.0),
        "head_x": .float(0.0),
        "head_y": .float(0.0),
        "head_z": .float(0.0),
        "orbit_speed": .float(1.4),
        "orbit_radius": .float(0.95),
        "orbit_freq_x": .float(2.0),
        "orbit_freq_y": .float(3.0),
        "orbit_freq_z": .float(1.0),
        "strand_count": .float(48.0),
        "sweep_turns": .float(2.0),
        "sweep_twist": .float(0.5),
        "clear": .bool(false),
        "base_color": .string("#66C2FFFF"),
        "metallic": .float(0.25),
        "roughness": .float(0.25),
        "emissive": .string("#2288FFFF"),
        "emissive_strength": .float(1.1),
        "ibl_intensity": .float(1.0),
        "visible": .bool(true),
        "double_sided": .bool(true),
    ]

    // GPU particle trail state (32 bytes per strand)
    private struct TrailStrandState {
        var trackedParticleIndex: UInt32 = 0xFFFF_FFFF
        var prevAge: Float = -1.0
        var activeCount: UInt32 = 0
        var headIndex: UInt32 = 0
        var lastPos: SIMD4<Float> = .zero // xyz = last pos, w = alive (1 or 0)
    }

    private struct ParticleTrailUniforms {
        var strandCount: UInt32
        var trailLength: UInt32
        var particleCapacity: UInt32
        var frameCounter: UInt32
        var ringSides: UInt32
        var ringCols: UInt32
        var style: UInt32            // 0 = tube, 1 = ribbon, 2 = starTube
        var closedRing: UInt32
        var headWidth: Float
        var tailWidth: Float
        var twistTotal: Float
        var jumpThresholdSq: Float
    }

    // Parameters
    public private(set) var trailMode: TrailMode = .lissajous
    private var style: CrossSectionStyle = .tube
    private var allParticles: Bool = true
    private var trailLength: Int = 32
    private var headWidth: Double = 0.045
    private var tailWidth: Double = 0.003
    private var radialSegments: Int = 6
    private var headX: Double = 0.0
    private var headY: Double = 0.0
    private var headZ: Double = 0.0
    private var orbitSpeed: Double = 1.4
    private var orbitRadius: Double = 0.95
    private var orbitFreqX: Double = 2.0
    private var orbitFreqY: Double = 3.0
    private var orbitFreqZ: Double = 1.0
    private var strandCount: Int = 48
    private var sweepTurns: Double = 2.0
    private var sweepTwist: Double = 0.5
    public private(set) var activeStrandCount: Int = 1

    // CPU-mode strands (Lissajous / Follow Point / Follow Geometry / Mesh Point Trails / Sweep)
    private var strands: [[SIMD3<Float>]] = [[]]
    private var targetWorldPosition: SIMD3<Float>?
    private var targetGeo: ModelSceneData?
    private weak var targetParticles: Particles3DNode?
    private var userExplicitlyChoseMode = false
    private var userExplicitlyChoseStyle = false

    // Zero-copy GPU buffers for Satin + GPU Particle Trails compute kernels
    private let updateParticleTrailsPSO: MTLComputePipelineState?
    private let buildParticleTrailMeshPSO: MTLComputePipelineState?
    private var strandStateBuffer: MTLBuffer?
    private var strandHistoryBuffer: MTLBuffer?
    public private(set) var gpuPositionBuffer: MTLBuffer?
    public private(set) var gpuNormalBuffer: MTLBuffer?
    public private(set) var gpuVertexCount: Int = 0
    private var allocatedTopologyKey: (strands: Int, length: Int, style: CrossSectionStyle, radial: Int)?
    private var frameCounter: UInt32 = 0
    private var gpuModeActive = false

    private var animTime: Double = 0
    private var lastTick: CFTimeInterval = CACurrentMediaTime()
    private var lastStepTimestamp: CFTimeInterval = 0
    private var trailDirty = true
    private var cpuOutputDirty = true
    private var cachedOutputScene: ModelSceneData?

    public init(id: NodeID, context: RenderContext) throws {
        if let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
           let upd = lib.makeFunction(name: "updateParticleTrailsCS"),
           let bld = lib.makeFunction(name: "buildParticleTrailMeshCS") {
            self.updateParticleTrailsPSO = try? context.device.makeComputePipelineState(function: upd)
            self.buildParticleTrailMeshPSO = try? context.device.makeComputePipelineState(function: bld)
        } else {
            self.updateParticleTrailsPSO = nil
            self.buildParticleTrailMeshPSO = nil
        }

        var box = ProceduralMeshBuilder.Spec()
        box.shape = .box
        box.boxW = 0.05; box.boxH = 0.05; box.boxD = 0.05
        try super.init(id: id, scene: ProceduralMeshBuilder.build(box), url: URL(fileURLWithPath: "/procedural/trail3d"), context: context)
        self.autoCenter = false
        self.doubleSided = true
        seedInitialTrail()
        rebuildCPUTrailInPlace()
    }

    public override var statusBadge: String? {
        if targetParticles != nil && trailMode == .pointTrails {
            let tag = allParticles ? "1:1" : "×\(activeStrandCount)"
            return "Trail 3D · Particles \(tag) (\(activeStrandCount))"
        }
        return "Trail 3D · \(trailMode.rawValue) · \(style.rawValue)"
    }

    public var isTrailAnimated: Bool {
        if targetParticles != nil && (trailMode == .pointTrails || trailMode == .followGeometry) {
            return true
        }
        switch trailMode {
        case .lissajous, .sweepRevolve:
            return abs(orbitSpeed) > 1e-4
        case .followPoint, .followGeometry, .pointTrails:
            return true
        }
    }

    public override var needsRender: Bool {
        trailDirty || isTrailAnimated || super.needsRender
    }

    public override var needsStageRender: Bool {
        trailDirty || isTrailAnimated || super.needsStageRender
    }

    /// Binds a live `Particles3DNode` as the trail target. Automatically switches from the default
    /// `Lissajous` demo curve to 1:1 `Point Trails` (and lightweight `Ribbon` unless user picked `Tube`)
    /// so every single particle gets its own dedicated trail at 60 FPS!
    public func setTargetParticles(_ particles: Particles3DNode?) {
        let changed = (particles !== targetParticles)
        targetParticles = particles
        if particles != nil {
            if !userExplicitlyChoseMode && trailMode == .lissajous {
                trailMode = .pointTrails
            }
            if !userExplicitlyChoseStyle && style == .tube {
                style = .ribbon
            }
        }
        if changed {
            resetParticleTrailBuffers()
            trailDirty = true
        }
    }

    /// Updates live world position of a wired `target` Model3DNode so `Follow Geometry` tracks transforms directly.
    public func setTargetTransform(position: SIMD3<Float>?) {
        targetWorldPosition = position
    }

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        targetGeo = geometries["target"]?.scene
    }

    public override var outputGeometry: ModelSceneData {
        if !cpuOutputDirty, let cached = cachedOutputScene { return cached }
        let synced = syncSceneFromGPUBuffers()
        cachedOutputScene = synced
        cpuOutputDirty = false
        return synced
    }

    private func syncSceneFromGPUBuffers() -> ModelSceneData {
        guard let posBuf = gpuPositionBuffer,
              let normBuf = gpuNormalBuffer,
              gpuVertexCount == scene.vertices.count,
              gpuVertexCount > 0 else {
            return scene
        }
        let posPtr = posBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)
        let normPtr = normBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)
        var verts = scene.vertices
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var anyNonZero = false
        for i in 0..<gpuVertexCount {
            let p = posPtr[i]
            let n = normPtr[i]
            verts[i].position = SIMD4(p.x, p.y, p.z, 1)
            verts[i].normal = SIMD4(n.x, n.y, n.z, 0)
            if simd_length_squared(p) > 1e-8 {
                minB = simd_min(minB, p)
                maxB = simd_max(maxB, p)
                anyNonZero = true
            }
        }
        if !anyNonZero {
            minB = SIMD3(-0.5, -0.5, -0.5)
            maxB = SIMD3(0.5, 0.5, 0.5)
        }
        return ModelSceneData(
            vertices: verts,
            indices: scene.indices,
            quadEdgeIndices: scene.quadEdgeIndices,
            submeshes: scene.submeshes,
            materials: scene.materials,
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: "Trail 3D"
        )
    }

    private func resetParticleTrailBuffers() {
        strandStateBuffer = nil
        strandHistoryBuffer = nil
        allocatedTopologyKey = nil
    }

    private func ringParams() -> (ringSides: Int, ringCols: Int, closedRing: Bool) {
        switch style {
        case .ribbon:
            return (1, 2, false)
        case .tube:
            let s = min(max(radialSegments, 3), 24)
            return (s, s + 1, true)
        case .starTube:
            let s = max(6, (min(max(radialSegments, 6), 24) / 2) * 2)
            return (s, s + 1, true)
        }
    }

    /// Allocates fixed topology + persistent GPU position/normal buffers ONCE per `(strands, length, style, radial)`
    /// so every frame updates vertices in-place with ZERO Satin mesh/material rebuilds!
    private func ensurePersistentTopology(strandCount sCount: Int, length nPts: Int) {
        let clampedStrands = max(1, min(sCount, 16_384))
        let (ringSides, ringCols, _) = ringParams()
        // Keep total vertex count cleanly under ~480K so 100% of particles get 1:1 trails at locked 60 FPS!
        let maxVertBudget = 480_000
        let maxLenForBudget = max(4, maxVertBudget / max(1, clampedStrands * ringCols))
        let clampedLen = max(2, min(nPts, min(256, maxLenForBudget)))
        activeStrandCount = clampedStrands
        let key = (strands: clampedStrands, length: clampedLen, style: style, radial: radialSegments)
        if let cur = allocatedTopologyKey,
           cur.strands == key.strands,
           cur.length == key.length,
           cur.style == key.style,
           cur.radial == key.radial,
           gpuPositionBuffer != nil,
           gpuNormalBuffer != nil {
            return
        }
        allocatedTopologyKey = key

        let vertsPerStrand = clampedLen * ringCols
        let totalVerts = clampedStrands * vertsPerStrand
        let segsPerRing = ringSides
        let trisPerStrand = (clampedLen - 1) * segsPerRing * 2
        let totalIndices = clampedStrands * trisPerStrand * 3

        var verts = [ModelVertex]()
        verts.reserveCapacity(totalVerts)
        var indices = [UInt32]()
        indices.reserveCapacity(totalIndices)

        for s in 0..<clampedStrands {
            let baseVertex = UInt32(s * vertsPerStrand)
            for i in 0..<clampedLen {
                let u = Float(i) / Float(max(1, clampedLen - 1))
                for c in 0..<ringCols {
                    let v = Float(c) / Float(max(1, ringCols - 1))
                    verts.append(ModelVertex(position: .zero, normal: SIMD3(0, 1, 0), uv: SIMD2(u, v)))
                }
            }
            for i in 0..<(clampedLen - 1) {
                for seg in 0..<segsPerRing {
                    let a = baseVertex + UInt32(i * ringCols + seg)
                    let b = baseVertex + UInt32(i * ringCols + seg + 1)
                    let c = baseVertex + UInt32((i + 1) * ringCols + seg + 1)
                    let d = baseVertex + UInt32((i + 1) * ringCols + seg)
                    indices.append(contentsOf: [a, b, c, a, c, d])
                }
            }
        }

        gpuVertexCount = totalVerts
        let vec3Bytes = max(16, totalVerts * MemoryLayout<SIMD3<Float>>.stride)
        gpuPositionBuffer = context.device.makeBuffer(length: vec3Bytes, options: .storageModeShared)
        gpuNormalBuffer = context.device.makeBuffer(length: vec3Bytes, options: .storageModeShared)
        if let p = gpuPositionBuffer { memset(p.contents(), 0, vec3Bytes) }
        if let n = gpuNormalBuffer { memset(n.contents(), 0, vec3Bytes) }

        // Allocate GPU strand state & history ring buffers for Particles 3D tracking
        let stateBytes = clampedStrands * MemoryLayout<TrailStrandState>.stride
        let initStates = [TrailStrandState](repeating: TrailStrandState(), count: clampedStrands)
        strandStateBuffer = initStates.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: stateBytes, options: .storageModeShared)
        }
        let histBytes = clampedStrands * clampedLen * MemoryLayout<SIMD4<Float>>.stride
        strandHistoryBuffer = context.device.makeBuffer(length: max(16, histBytes), options: .storageModePrivate)

        // Publish topology ONCE to Satin so Satin binds our persistent GPU vertex buffers zero-copy
        let staticScene = ModelSceneData(
            vertices: verts,
            indices: indices,
            quadEdgeIndices: [],
            submeshes: [ModelSubmesh(indexOffset: 0, indexCount: indices.count, materialIndex: 0)],
            materials: [ModelMaterial(name: "Trail 3D")],
            minBounds: SIMD3(-3.0, -3.0, -3.0),
            maxBounds: SIMD3(3.0, 3.0, 3.0),
            formatLabel: "Trail 3D"
        )
        replaceScene(staticScene)
    }

    private func seedInitialTrail() {
        strands = [[]]
        if trailMode == .lissajous {
            let count = min(max(trailLength, 8), 256)
            var pts: [SIMD3<Float>] = []
            pts.reserveCapacity(count)
            let dt = 0.025
            for i in (0..<count).reversed() {
                let t = animTime - Double(i) * dt * max(0.2, abs(orbitSpeed))
                pts.append(lissajousPoint(at: t))
            }
            strands = [pts]
        }
    }

    private func lissajousPoint(at t: Double) -> SIMD3<Float> {
        let r = Float(orbitRadius)
        let x = Float(sin(t * orbitFreqX)) * r
        let y = Float(sin(t * orbitFreqY + 0.7)) * r * 0.65
        let z = Float(cos(t * orbitFreqZ)) * r
        return SIMD3(x, y, z)
    }

    /// Advances trails once per frame. When a `Particles3DNode` is wired, runs 100% on GPU directly
    /// from `particles.particleBuffer` into our zero-copy Satin vertex buffers!
    public func stepTrail(on commandBuffer: MTLCommandBuffer? = nil, forceStep: Bool = false) {
        let now = CACurrentMediaTime()
        if !forceStep && (now - lastStepTimestamp) < 0.002 && !trailDirty { return }
        let dt = min(max(now - lastTick, 0), 0.1)
        lastTick = now
        lastStepTimestamp = now

        // GPU 1:1 Dedicated Particle Trails path when a live Particles3DNode is wired!
        if let particles = targetParticles,
           (trailMode == .pointTrails || trailMode == .followGeometry),
           let pBuf = particles.particleBuffer,
           let cmd = commandBuffer,
           let updPSO = updateParticleTrailsPSO,
           let bldPSO = buildParticleTrailMeshPSO {
            let cap = max(1, particles.capacity)
            let requestedStrands: Int
            if trailMode == .followGeometry {
                requestedStrands = 1
            } else if allParticles {
                requestedStrands = min(cap, 16_384)
            } else {
                requestedStrands = min(cap, max(1, strandCount))
            }
            let requestedLen = min(max(trailLength, 4), 256)
            ensurePersistentTopology(strandCount: requestedStrands, length: requestedLen)
            let sCount = allocatedTopologyKey?.strands ?? requestedStrands
            let nPts = allocatedTopologyKey?.length ?? requestedLen
            guard let stateBuf = strandStateBuffer,
                  let histBuf = strandHistoryBuffer,
                  let posBuf = gpuPositionBuffer,
                  let normBuf = gpuNormalBuffer else { return }

            gpuModeActive = true
            trailDirty = false
            cpuOutputDirty = true
            frameCounter &+= 1

            let (ringSides, ringCols, closedRing) = ringParams()
            let styleIdx: UInt32 = switch style {
            case .tube: 0
            case .ribbon: 1
            case .starTube: 2
            }
            var u = ParticleTrailUniforms(
                strandCount: UInt32(sCount),
                trailLength: UInt32(nPts),
                particleCapacity: UInt32(cap),
                frameCounter: frameCounter,
                ringSides: UInt32(ringSides),
                ringCols: UInt32(ringCols),
                style: styleIdx,
                closedRing: closedRing ? 1 : 0,
                headWidth: Float(max(0.002, headWidth)),
                tailWidth: Float(max(0.001, tailWidth)),
                twistTotal: Float(sweepTwist) * Float.pi * 2.0,
                jumpThresholdSq: 4.0 * 4.0
            )

            // Pass 1: Update each strand's particle history ring buffer on GPU (with respawn reset!)
            if let enc = cmd.makeComputeCommandEncoder() {
                enc.setComputePipelineState(updPSO)
                enc.setBuffer(pBuf, offset: 0, index: 0)
                enc.setBuffer(stateBuf, offset: 0, index: 1)
                enc.setBuffer(histBuf, offset: 0, index: 2)
                enc.setBytes(&u, length: MemoryLayout<ParticleTrailUniforms>.stride, index: 3)
                let tg = min(updPSO.maxTotalThreadsPerThreadgroup, 64)
                let groups = (sCount + tg - 1) / tg
                enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1))
                enc.endEncoding()
            }

            // Pass 2: Build parallel-transport 3D tubes/ribbons for all strands straight into Satin's GPU buffers
            if let enc = cmd.makeComputeCommandEncoder() {
                enc.setComputePipelineState(bldPSO)
                enc.setBuffer(stateBuf, offset: 0, index: 0)
                enc.setBuffer(histBuf, offset: 0, index: 1)
                enc.setBuffer(posBuf, offset: 0, index: 2)
                enc.setBuffer(normBuf, offset: 0, index: 3)
                enc.setBytes(&u, length: MemoryLayout<ParticleTrailUniforms>.stride, index: 4)
                let tg = min(bldPSO.maxTotalThreadsPerThreadgroup, 64)
                let groups = (sCount + tg - 1) / tg
                enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1))
                enc.endEncoding()
            }
            return
        }

        gpuModeActive = false
        let maxPts = min(max(trailLength, 4), 256)

        switch trailMode {
        case .lissajous:
            if abs(orbitSpeed) > 1e-4 {
                animTime += dt * orbitSpeed
                appendPoint(lissajousPoint(at: animTime), toStrand: 0, maxLen: maxPts)
                trailDirty = true
            }
        case .followPoint:
            let p = SIMD3<Float>(Float(headX), Float(headY), Float(headZ))
            if strands.isEmpty || strands[0].isEmpty || simd_length(strands[0].last! - p) > 0.002 {
                appendPoint(p, toStrand: 0, maxLen: maxPts)
                trailDirty = true
            }
        case .followGeometry:
            let p: SIMD3<Float>
            if let tp = targetWorldPosition {
                p = tp
            } else if let g = targetGeo {
                p = (g.minBounds + g.maxBounds) * 0.5
            } else {
                animTime += dt * max(0.2, orbitSpeed)
                p = lissajousPoint(at: animTime)
            }
            if strands.isEmpty || strands[0].isEmpty || simd_length(strands[0].last! - p) > 0.002 {
                appendPoint(p, toStrand: 0, maxLen: maxPts)
                trailDirty = true
            }
        case .pointTrails:
            let count = min(max(strandCount, 1), 64)
            if strands.count != count {
                strands = Array(repeating: [], count: count)
            }
            animTime += dt * max(0.15, orbitSpeed)
            if let g = targetGeo, !g.vertices.isEmpty {
                let offset = targetWorldPosition ?? .zero
                let vCount = g.vertices.count
                for s in 0..<count {
                    let idx = (s * vCount) / count
                    let v = g.vertices[idx]
                    let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z) + offset
                    appendPoint(p, toStrand: s, maxLen: maxPts)
                }
            } else {
                for s in 0..<count {
                    let fi = Double(s) / Double(count)
                    let phase = fi * Double.pi * 2.0
                    let r = Float(orbitRadius) * Float(0.45 + 0.55 * sin(animTime * 0.7 + phase * 2.0))
                    let a = Float(animTime * orbitFreqX + phase)
                    let y = Float(sin(animTime * orbitFreqY * 0.6 + phase * 3.0)) * Float(orbitRadius) * 0.6
                    appendPoint(SIMD3<Float>(cos(a) * r, y, sin(a) * r), toStrand: s, maxLen: maxPts)
                }
            }
            trailDirty = true
        case .sweepRevolve:
            if abs(orbitSpeed) > 1e-4 {
                animTime += dt * orbitSpeed
                trailDirty = true
            }
        }

        if trailDirty {
            rebuildCPUTrailInPlace()
        }
    }

    private func appendPoint(_ p: SIMD3<Float>, toStrand idx: Int, maxLen: Int) {
        while strands.count <= idx { strands.append([]) }
        strands[idx].append(p)
        if strands[idx].count > maxLen {
            strands[idx].removeFirst(strands[idx].count - maxLen)
        }
    }

    public override func render(_ commandBuffer: MTLCommandBuffer) {
        stepTrail(on: commandBuffer)
        super.render(commandBuffer)
    }

    /// Writes CPU-mode trails directly into our persistent GPU vertex buffers (zero Satin rebuilds!).
    private func rebuildCPUTrailInPlace() {
        trailDirty = false
        cpuOutputDirty = true

        let activeStrands: [[SIMD3<Float>]]
        let targetStrandCount: Int
        let nPts = min(max(trailLength, 4), 256)
        if trailMode == .sweepRevolve {
            targetStrandCount = 1
            var pts: [SIMD3<Float>] = []
            pts.reserveCapacity(nPts)
            let turns = Float(max(0.25, sweepTurns))
            let rad = Float(max(0.05, orbitRadius))
            let phase = Float(animTime)
            for i in 0..<nPts {
                let u = Float(i) / Float(max(1, nPts - 1))
                let angle = u * Float.pi * 2.0 * turns + phase
                let profileR = rad * (0.45 + 0.55 * sin(u * Float.pi * Float(max(0.5, orbitFreqX))))
                let y = (u - 0.5) * rad * 1.8
                pts.append(SIMD3(cos(angle) * profileR, y, sin(angle) * profileR))
            }
            activeStrands = [pts]
        } else {
            targetStrandCount = max(1, strands.count)
            activeStrands = strands
        }

        ensurePersistentTopology(strandCount: targetStrandCount, length: nPts)
        guard let posBuf = gpuPositionBuffer, let normBuf = gpuNormalBuffer else { return }
        let posPtr = posBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)
        let normPtr = normBuf.contents().assumingMemoryBound(to: SIMD3<Float>.self)

        let (ringSides, ringCols, closedRing) = ringParams()
        let vertsPerStrand = nPts * ringCols
        let rHead = Float(max(0.002, headWidth))
        let rTail = Float(max(0.001, tailWidth))
        let twistTotal = Float(sweepTwist) * Float.pi * 2.0

        for s in 0..<targetStrandCount {
            let strandOffset = s * vertsPerStrand
            let rawPts = s < activeStrands.count ? activeStrands[s] : []
            guard rawPts.count >= 2 else {
                let p = rawPts.first ?? .zero
                for v in 0..<vertsPerStrand {
                    posPtr[strandOffset + v] = p
                    normPtr[strandOffset + v] = SIMD3(0, 1, 0)
                }
                continue
            }

            // Resample/pad rawPts cleanly to exact `nPts` rings
            var prevTangent = SIMD3<Float>(0, 1, 0)
            var prevNormal = SIMD3<Float>(1, 0, 0)
            let lastRaw = rawPts.count - 1

            for i in 0..<nPts {
                let u = Float(i) / Float(max(1, nPts - 1))
                let fIdx = u * Float(lastRaw)
                let i0 = min(lastRaw, Int(floor(fIdx)))
                let i1 = min(lastRaw, i0 + 1)
                let frac = fIdx - Float(i0)
                let p = rawPts[i0] + (rawPts[i1] - rawPts[i0]) * frac

                let pPrev = rawPts[max(0, i0 - 1)]
                let pNext = rawPts[min(lastRaw, i1 + 1)]
                let rawTan = pNext - pPrev
                let tangent = simd_length(rawTan) > 1e-5 ? simd_normalize(rawTan) : prevTangent

                var normal: SIMD3<Float>
                if i == 0 {
                    let ref = abs(tangent.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                    normal = simd_normalize(simd_cross(tangent, ref))
                } else {
                    let axis = simd_cross(prevTangent, tangent)
                    let axisLen = simd_length(axis)
                    if axisLen > 1e-5 {
                        let angle = acos(min(max(simd_dot(prevTangent, tangent), -1), 1))
                        let q = simd_quatf(angle: angle, axis: axis / axisLen)
                        normal = simd_normalize(q.act(prevNormal))
                    } else {
                        normal = prevNormal
                    }
                    normal = normal - tangent * simd_dot(normal, tangent)
                    normal = simd_length(normal) > 1e-5 ? simd_normalize(normal) : SIMD3<Float>(1, 0, 0)
                }
                let binormal = simd_normalize(simd_cross(tangent, normal))
                prevTangent = tangent
                prevNormal = normal

                let width = rTail + (rHead - rTail) * u
                let twistAngle = u * twistTotal
                let ringBase = strandOffset + i * ringCols

                if !closedRing {
                    let dir = normal * cos(twistAngle) + binormal * sin(twistAngle)
                    let faceN = binormal * cos(twistAngle) - normal * sin(twistAngle)
                    posPtr[ringBase] = p - dir * width
                    normPtr[ringBase] = faceN
                    posPtr[ringBase + 1] = p + dir * width
                    normPtr[ringBase + 1] = faceN
                } else {
                    for c in 0...ringSides {
                        let v = Float(c) / Float(ringSides)
                        let theta = v * Float.pi * 2.0 + twistAngle
                        let starScale: Float = (style == .starTube && (c % 2 == 1)) ? 0.52 : 1.0
                        let radialDir = normal * cos(theta) + binormal * sin(theta)
                        posPtr[ringBase + c] = p + radialDir * (width * starScale)
                        normPtr[ringBase + c] = radialDir
                    }
                }
            }
        }
    }

    public override var paramSpecs: [ParamSpec] {
        [
            ParamSpec("mode", .choice(TrailMode.allCases.map(\.rawValue)), "Trail source: Lissajous, Follow Point, Follow Geometry, Point Trails (wire Particles 3D), or Sweep / Revolve", group: "Trail 3D"),
            ParamSpec("style", .choice(CrossSectionStyle.allCases.map(\.rawValue)), "Cross-section geometry: Tube, Ribbon, or Star Tube", group: "Trail 3D"),
            ParamSpec("all_particles", .bool, "Give EVERY particle in a wired Particles 3D node its own dedicated 1:1 trail", group: "Trail 3D"),
            ParamSpec("length", .number(4...256), "Trail history samples / sweep segments", group: "Trail 3D", step: 1),
            ParamSpec("head_width", .number(0.002...2.0), "Radius / width at trail head", group: "Trail 3D", step: 0.005),
            ParamSpec("tail_width", .number(0.001...2.0), "Radius / width at trail tail", group: "Trail 3D", step: 0.005),
            ParamSpec("radial_segments", .number(3...24), "Tube radial cross-section smoothness", group: "Trail 3D", step: 1),
            ParamSpec("strand_count", .number(1...4096), "Manual strand count when All Particles 1:1 is OFF (or for non-particle Point Trails)", group: "Trail 3D", step: 1),
            ParamSpec("head_x", .number(-10...10), "Follow Point X (modulatable via LFO / Audio / Vision)", group: "Trail 3D", step: 0.01, unbounded: true),
            ParamSpec("head_y", .number(-10...10), "Follow Point Y (modulatable via LFO / Audio / Vision)", group: "Trail 3D", step: 0.01, unbounded: true),
            ParamSpec("head_z", .number(-10...10), "Follow Point Z (modulatable via LFO / Audio / Vision)", group: "Trail 3D", step: 0.01, unbounded: true),
            ParamSpec("orbit_speed", .number(-6.0...6.0), "Autonomous curve / sweep animation speed", group: "Trail 3D", step: 0.05),
            ParamSpec("orbit_radius", .number(0.05...10.0), "Curve / sweep radius", group: "Trail 3D", step: 0.02),
            ParamSpec("orbit_freq_x", .number(0.25...8.0), "Lissajous X frequency / profile wave", group: "Trail 3D", step: 0.25),
            ParamSpec("orbit_freq_y", .number(0.25...8.0), "Lissajous Y frequency", group: "Trail 3D", step: 0.25),
            ParamSpec("orbit_freq_z", .number(0.25...8.0), "Lissajous Z frequency", group: "Trail 3D", step: 0.25),
            ParamSpec("sweep_turns", .number(0.25...8.0), "Helix turns in Sweep / Revolve mode", group: "Trail 3D", step: 0.1),
            ParamSpec("sweep_twist", .number(-6.0...6.0), "Cross-section twist along trail length", group: "Trail 3D", step: 0.1),
            ParamSpec("clear", .bool, "Clear trail history buffer", group: "Trail 3D"),

            // Transform
            ParamSpec("pos_x", .number(-20...20), "X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "X rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Y rotation", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Z rotation", group: "Transform", step: 0.1, unbounded: true),

            // Material
            ParamSpec("base_color", .color, "Base color", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive glow color", group: "Material"),
            ParamSpec("emissive_strength", .number(0...8), "Emissive glow intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "IBL intensity", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show in Render 3D / 3D Stage", group: "Material"),
            ParamSpec("double_sided", .bool, "Render both sides of ribbon", group: "Material"),
        ]
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(trailMode.rawValue)
        case "style": .string(style.rawValue)
        case "all_particles": .bool(allParticles)
        case "length": .float(Double(trailLength))
        case "head_width": .float(headWidth)
        case "tail_width": .float(tailWidth)
        case "radial_segments": .float(Double(radialSegments))
        case "head_x": .float(headX)
        case "head_y": .float(headY)
        case "head_z": .float(headZ)
        case "orbit_speed": .float(orbitSpeed)
        case "orbit_radius": .float(orbitRadius)
        case "orbit_freq_x": .float(orbitFreqX)
        case "orbit_freq_y": .float(orbitFreqY)
        case "orbit_freq_z": .float(orbitFreqZ)
        case "strand_count": .float(Double(strandCount))
        case "sweep_turns": .float(sweepTurns)
        case "sweep_twist": .float(sweepTwist)
        case "clear": .bool(false)
        default: super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)):
            if let m = TrailMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                trailMode = m
                userExplicitlyChoseMode = true
                seedInitialTrail()
                resetParticleTrailBuffers()
            }
        case ("style", .string(let s)):
            if let st = CrossSectionStyle.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                style = st
                userExplicitlyChoseStyle = true
            }
        case ("all_particles", .bool(let b)):
            allParticles = b
            resetParticleTrailBuffers()
        case ("length", .float(let v)): trailLength = Int(clampingRounded: v, to: 4...256)
        case ("head_width", .float(let v)): headWidth = min(max(v, 0.002), 2.0)
        case ("tail_width", .float(let v)): tailWidth = min(max(v, 0.001), 2.0)
        case ("radial_segments", .float(let v)): radialSegments = Int(clampingRounded: v, to: 3...24)
        case ("head_x", .float(let v)) where v.isFinite: headX = v
        case ("head_y", .float(let v)) where v.isFinite: headY = v
        case ("head_z", .float(let v)) where v.isFinite: headZ = v
        case ("orbit_speed", .float(let v)): orbitSpeed = min(max(v, -6.0), 6.0)
        case ("orbit_radius", .float(let v)): orbitRadius = min(max(v, 0.05), 10.0)
        case ("orbit_freq_x", .float(let v)): orbitFreqX = min(max(v, 0.25), 8.0)
        case ("orbit_freq_y", .float(let v)): orbitFreqY = min(max(v, 0.25), 8.0)
        case ("orbit_freq_z", .float(let v)): orbitFreqZ = min(max(v, 0.25), 8.0)
        case ("strand_count", .float(let v)): strandCount = Int(clampingRounded: v, to: 1...4096)
        case ("sweep_turns", .float(let v)): sweepTurns = min(max(v, 0.25), 8.0)
        case ("sweep_twist", .float(let v)): sweepTwist = min(max(v, -6.0), 6.0)
        case ("clear", .bool(let b)) where b:
            strands = [[]]
            resetParticleTrailBuffers()
        default:
            super.setParam(name, value)
            return
        }
        trailDirty = true
        if !gpuModeActive {
            rebuildCPUTrailInPlace()
        } else {
            markDirty()
        }
    }

    // MARK: - 100% GPU Metal Compute Particle Trail Shaders

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    // Exact match to Particles3DNode.GPUParticle (80 bytes)
    struct GPUParticle {
        float4 position;   // xyz = world position, w = age
        float4 velocity;   // xyz = velocity, w = lifetime (0 = never spawned)
        float4 color;
        float4 rotation;
        float4 properties;
    };

    struct TrailStrandState {
        uint trackedParticleIndex;
        float prevAge;
        uint activeCount;
        uint headIndex;
        float4 lastPos;    // xyz = last pos, w = alive (1 or 0)
    };

    struct ParticleTrailUniforms {
        uint strandCount;
        uint trailLength;
        uint particleCapacity;
        uint frameCounter;
        uint ringSides;
        uint ringCols;
        uint style;        // 0 = tube, 1 = ribbon, 2 = starTube
        uint closedRing;
        float headWidth;
        float tailWidth;
        float twistTotal;
        float jumpThresholdSq;
    };

    static inline bool particleIsAlive(GPUParticle p) {
        return p.velocity.w > 0.0001 && p.position.w >= 0.0 && p.position.w < p.velocity.w;
    }

    kernel void updateParticleTrailsCS(
        device const GPUParticle* particles [[buffer(0)]],
        device TrailStrandState* states [[buffer(1)]],
        device float4* history [[buffer(2)]],
        constant ParticleTrailUniforms& u [[buffer(3)]],
        uint sid [[thread_position_in_grid]]
    ) {
        if (sid >= u.strandCount) return;
        TrailStrandState st = states[sid];
        uint cap = max(u.particleCapacity, 1u);
        uint len = max(u.trailLength, 2u);
        uint histBase = sid * len;

        // Strict 1:1 dedicated particle ownership: strand `sid` ALWAYS tracks particle `pIdx`!
        uint pIdx = (u.strandCount >= cap) ? sid : ((sid * cap) / max(1u, u.strandCount));
        if (pIdx >= cap) {
            st.lastPos.w = 0.0;
            st.activeCount = 0u;
            states[sid] = st;
            return;
        }

        GPUParticle cur = particles[pIdx];
        if (!particleIsAlive(cur)) {
            st.trackedParticleIndex = pIdx;
            st.prevAge = -1.0;
            st.lastPos.w = 0.0;
            st.activeCount = 0u;
            states[sid] = st;
            return;
        }

        float3 newPos = cur.position.xyz;
        float age = cur.position.w;

        // Detect first spawn, respawn (age reset), or teleport jump so trails never streak across space
        bool resetHistory = (st.activeCount == 0u) || (st.trackedParticleIndex != pIdx) || (st.lastPos.w < 0.5);
        if (!resetHistory) {
            float3 diff = newPos - st.lastPos.xyz;
            if (age + 0.001 < st.prevAge || dot(diff, diff) > u.jumpThresholdSq) {
                resetHistory = true;
            }
        }

        st.trackedParticleIndex = pIdx;
        if (resetHistory) {
            for (uint i = 0; i < len; i++) {
                history[histBase + i] = float4(newPos, 1.0);
            }
            st.headIndex = 0u;
            st.activeCount = 1u;
        } else {
            uint nextHead = (st.headIndex + 1u) % len;
            history[histBase + nextHead] = float4(newPos, 1.0);
            st.headIndex = nextHead;
            st.activeCount = min(st.activeCount + 1u, len);
        }

        st.prevAge = age;
        st.lastPos = float4(newPos, 1.0);
        states[sid] = st;
    }

    kernel void buildParticleTrailMeshCS(
        device const TrailStrandState* states [[buffer(0)]],
        device const float4* history [[buffer(1)]],
        device float3* outPositions [[buffer(2)]],
        device float3* outNormals [[buffer(3)]],
        constant ParticleTrailUniforms& u [[buffer(4)]],
        uint sid [[thread_position_in_grid]]
    ) {
        if (sid >= u.strandCount) return;
        TrailStrandState st = states[sid];
        uint len = max(u.trailLength, 2u);
        uint cols = u.ringCols;
        uint vertsPerStrand = len * cols;
        uint strandBase = sid * vertsPerStrand;
        uint histBase = sid * len;

        // Collapse dead or single-point trails cleanly to zero-area degenerate points
        if (st.lastPos.w < 0.5 || st.activeCount < 2u) {
            float3 p = st.lastPos.xyz;
            for (uint v = 0; v < vertsPerStrand; v++) {
                outPositions[strandBase + v] = p;
                outNormals[strandBase + v] = float3(0.0, 1.0, 0.0);
            }
            return;
        }

        uint active = min(st.activeCount, len);
        // Oldest sample index in ring buffer
        uint oldestIdx = (st.headIndex + len - (active - 1u)) % len;

        float3 prevTan = float3(0.0, 1.0, 0.0);
        float3 prevNorm = float3(1.0, 0.0, 0.0);

        for (uint i = 0; i < len; i++) {
            float uParam = float(i) / float(max(1u, len - 1u));
            // Map i in [0..len-1] smoothly across the [0..active-1] recorded trail points (0 = tail, len-1 = head)
            float fStep = uParam * float(active - 1u);
            uint s0 = min(active - 1u, uint(floor(fStep)));
            uint s1 = min(active - 1u, s0 + 1u);
            float frac = fStep - float(s0);

            uint h0 = (oldestIdx + s0) % len;
            uint h1 = (oldestIdx + s1) % len;
            float3 p = mix(history[histBase + h0].xyz, history[histBase + h1].xyz, frac);

            uint hPrev = (oldestIdx + (s0 > 0u ? s0 - 1u : 0u)) % len;
            uint hNext = (oldestIdx + min(active - 1u, s1 + 1u)) % len;
            float3 rawTan = history[histBase + hNext].xyz - history[histBase + hPrev].xyz;
            float tanLen = length(rawTan);
            float3 tangent = (tanLen > 1e-5) ? (rawTan / tanLen) : prevTan;

            float3 normal;
            if (i == 0u) {
                float3 ref = abs(tangent.y) < 0.9 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
                normal = normalize(cross(tangent, ref));
            } else {
                // Parallel transport
                float3 axis = cross(prevTan, tangent);
                float aLen = length(axis);
                if (aLen > 1e-5) {
                    float3 k = axis / aLen;
                    float cosA = clamp(dot(prevTan, tangent), -1.0, 1.0);
                    float sinA = sqrt(max(0.0, 1.0 - cosA * cosA));
                    // Rodrigues rotation of prevNorm around k
                    normal = prevNorm * cosA + cross(k, prevNorm) * sinA + k * dot(k, prevNorm) * (1.0 - cosA);
                } else {
                    normal = prevNorm;
                }
                normal = normal - tangent * dot(normal, tangent);
                float nLen = length(normal);
                normal = (nLen > 1e-5) ? (normal / nLen) : float3(1.0, 0.0, 0.0);
            }
            float3 binormal = normalize(cross(tangent, normal));
            prevTan = tangent;
            prevNorm = normal;

            // Smoothly taper width from tail -> head, and gently ramp in on newly born short trails
            float ageGrow = clamp(float(active) / 6.0, 0.0, 1.0);
            float width = mix(u.tailWidth, u.headWidth, uParam) * ageGrow;
            float twistAngle = uParam * u.twistTotal;
            uint ringBase = strandBase + i * cols;

            if (u.closedRing == 0u) {
                float3 dir = normal * cos(twistAngle) + binormal * sin(twistAngle);
                float3 faceN = binormal * cos(twistAngle) - normal * sin(twistAngle);
                outPositions[ringBase] = p - dir * width;
                outNormals[ringBase] = faceN;
                outPositions[ringBase + 1u] = p + dir * width;
                outNormals[ringBase + 1u] = faceN;
            } else {
                for (uint c = 0; c <= u.ringSides; c++) {
                    float vParam = float(c) / float(max(1u, u.ringSides));
                    float theta = vParam * 6.2831853 + twistAngle;
                    float starScale = (u.style == 2u && ((c & 1u) == 1u)) ? 0.52 : 1.0;
                    float3 radialDir = normal * cos(theta) + binormal * sin(theta);
                    outPositions[ringBase + c] = p + radialDir * (width * starScale);
                    outNormals[ringBase + c] = radialDir;
                }
            }
        }
    }
    """
}
