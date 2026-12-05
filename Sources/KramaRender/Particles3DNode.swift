//
//  Particles3DNode.swift
//  KramaRender
//
//  GPU 3D Particle System Node for the Patchbay & 3D Stage.
//  Uses Satin's FlockingRenderer skeleton for adding a GPU compute buffer directly to the Satin scene,
//  and ports the simulation, force-field, analytic curl-noise, collider, flocking, radix-sort, and
//  rendering kernels from MetalSprocketsParticles (Simulation.metal, Colliders.metal, Flocking.metal,
//  ParticleSort.metal, Rendering.metal).
//
//  -----------------------------------------------------------------------------
//  MIT License (MetalSprocketsParticles Shaders)
//
//  Copyright (c) 2026 Jonathan Wight
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//  -----------------------------------------------------------------------------

import Foundation
import KramaCore
import Metal
import QuartzCore
import Satin
import simd

/// GPU compute-driven 3D Particle System node (`particles3d` / `particles`) in the Patchbay **Spatial** category.
/// Simulates up to 65,536 particles entirely on the GPU (emit ring buffer, emitter shapes including wired 3D meshes,
/// lifetime, gravity, drag, Wind/Attractor/Vortex/analytic Curl Noise force fields, spatial-hash Boids flocking,
/// analytic & swept Plane/Sphere/Box/Capsule colliders, and screen-space scene depth collision) and feeds Satin's
/// scene directly via a GPU `InstanceMatrixUniforms` compute buffer plus optional sorted soft-sprite & collider
/// wireframe passes.
@MainActor
public final class Particles3DNode: Model3DNode, GeometryInputNode {
    public static let geometryInputPortNames: [String] = ["geometry", "emitter_mesh"]
    public static let textureInputPortNames: [String] = ["depth"]

    public enum RenderMode: String, CaseIterable, Sendable {
        case points = "Points"
        case sprite = "Sprite"
        case mesh = "Mesh"
        case both = "Both"
    }

    public enum ParticleMeshPreset: String, CaseIterable, Sendable {
        case sphere = "Sphere"
        case box = "Box"
        case octahedron = "Octahedron"
        case pyramid = "Pyramid"
    }

    public enum EmitterShape: String, CaseIterable, Sendable {
        case sphere = "Sphere"
        case point = "Point"
        case box = "Box"
        case plane = "Plane"
        case disc = "Disc"
        case cylinder = "Cylinder"
        case cone = "Cone"
        case torus = "Torus"
        case mesh = "Mesh"

        var rawKind: UInt32 {
            switch self {
            case .point: 0
            case .sphere: 1
            case .box: 2
            case .plane: 3
            case .disc: 4
            case .cylinder: 5
            case .cone: 6
            case .torus: 7
            case .mesh: 8
            }
        }
    }

    public enum BirthLocation: String, CaseIterable, Sendable {
        case volume = "Volume"
        case surface = "Surface"
        case vertices = "Vertices"

        var rawKind: UInt32 {
            switch self {
            case .volume: 0
            case .surface: 1
            case .vertices: 2
            }
        }
    }

    public enum BirthDirection: String, CaseIterable, Sendable {
        case normal = "Normal"
        case velocity = "Velocity"
        case tangent = "Tangent"

        var rawKind: UInt32 {
            switch self {
            case .velocity: 0
            case .normal: 1
            case .tangent: 2
            }
        }
    }

    public enum OrientationMode: String, CaseIterable, Sendable {
        case velocity = "Velocity"
        case tumbling = "Tumbling"
        case billboard = "Billboard"
        case yAligned = "Y-Aligned"
        case fixed = "Fixed"

        var rawKind: UInt32 {
            switch self {
            case .billboard: 0
            case .yAligned: 1
            case .velocity: 2
            case .fixed: 3
            case .tumbling: 4
            }
        }
    }

    public enum ColliderKind: String, CaseIterable, Sendable {
        case none = "None"
        case sphere = "Sphere"
        case box = "Box"
        case capsule = "Capsule"

        var rawKind: UInt32 {
            switch self {
            case .none: 0
            case .sphere: 2
            case .box: 3
            case .capsule: 4
            }
        }
    }

    public enum BlendMode: String, CaseIterable, Sendable {
        case additive = "Additive"
        case alpha = "Alpha"
        case screen = "Screen"
        case opaque = "Opaque"

        var rawKind: UInt32 {
            switch self {
            case .alpha: 0
            case .additive: 1
            case .screen: 2
            case .opaque: 3
            }
        }
    }

    public enum DebugMode: String, CaseIterable, Sendable {
        case none = "None"
        case age = "Age"
        case speed = "Speed"
        case lifeRemaining = "LifeRemaining"
        case slot = "Slot"
        case wireframe = "Wireframe"
        case overdraw = "Overdraw"

        var rawKind: UInt32 {
            switch self {
            case .none: 0
            case .wireframe: 1
            case .age: 3
            case .speed: 4
            case .lifeRemaining: 5
            case .slot: 6
            case .overdraw: 7
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "render_mode": .string(RenderMode.points.rawValue),
        "particle_mesh": .string(ParticleMeshPreset.sphere.rawValue),
        "capacity": .float(4096),
        "birth_rate": .float(800),
        "burst_count": .float(0),
        "emitter_shape": .string(EmitterShape.sphere.rawValue),
        "birth_location": .string(BirthLocation.volume.rawValue),
        "birth_direction": .string(BirthDirection.normal.rawValue),
        "emitter_radius": .float(0.45),
        "emitter_height": .float(1.0),
        "emitter_sweep": .float(360.0),
        "lifetime_min": .float(1.5),
        "lifetime_max": .float(3.2),
        "speed": .float(1.8),
        "velocity_x": .float(0.0),
        "velocity_y": .float(1.4),
        "velocity_z": .float(0.0),
        "velocity_spread": .float(0.75),
        "size": .float(0.014),
        "size_end": .float(0.2),
        "size_variation": .float(0.3),
        "spin_speed": .float(0.0),
        "orientation": .string(OrientationMode.billboard.rawValue),
        "velocity_stretch": .float(0.0),
        "gravity_y": .float(-2.2),
        "drag": .float(0.35),
        "turbulence": .float(2.8),
        "turbulence_scale": .float(1.1),
        "turbulence_speed": .float(0.8),
        "vortex_strength": .float(1.4),
        "attractor_strength": .float(0.0),
        "wind_x": .float(0.0),
        "wind_y": .float(0.0),
        "wind_z": .float(0.0),
        "wind_strength": .float(0.0),
        "flocking": .bool(false),
        "flock_radius": .float(0.45),
        "flock_separation": .float(1.8),
        "flock_alignment": .float(1.5),
        "flock_cohesion": .float(1.2),
        "floor_collider": .bool(true),
        "floor_y": .float(-1.0),
        "collider_kind": .string(ColliderKind.sphere.rawValue),
        "collider_x": .float(0.0),
        "collider_y": .float(-0.35),
        "collider_z": .float(0.0),
        "collider_radius": .float(0.45),
        "show_collider": .bool(false),
        "depth_collision": .bool(true),
        "depth_thickness": .float(0.25),
        "restitution": .float(0.65),
        "friction": .float(0.2),
        "collision_radius": .float(0.02),
        "die_on_collision": .bool(false),
        "base_color": .string("#E8ECF2"),
        "end_color": .string("#E8ECF2"),
        "emissive_strength": .float(0.35),
        "blend_mode": .string(BlendMode.alpha.rawValue),
        "softness": .float(0.08),
        "sort_particles": .bool(true),
        "debug_mode": .string(DebugMode.none.rawValue),
        "seed": .float(42),
        "paused": .bool(false),
        "reset_sim": .bool(false),
        "visible": .bool(true),
    ]

    // MARK: - GPU Buffer Structs (16-byte aligned, identical in Swift & Metal)

    public struct GPUParticle {
        public var position: SIMD4<Float>   // xyz = position, w = age
        public var velocity: SIMD4<Float>   // xyz = velocity, w = lifetime (0 = dead)
        public var color: SIMD4<Float>      // HSVA variation offset
        public var rotation: SIMD4<Float>   // x = angle, y = angularVelocity, z = initialFrame, w = frameRate
        public var properties: SIMD4<Float> // x = sizeScale, y = restitutionOffset, z = frictionOffset, w = packed tint
    }

    struct GPUEmitterMeshTriangle {
        var a: SIMD4<Float> // xyz = vertex A, w = cumulative normalized area 0...1
        var b: SIMD4<Float>
        var c: SIMD4<Float>
    }

    struct GPUParticleShapeData {
        var kind: UInt32
        var birthLocation: UInt32
        var birthDirection: UInt32
        var sweep: Float
        var centerAndRadius: SIMD4<Float>      // xyz = center, w = radius
        var sizeAndHeight: SIMD4<Float>        // xyz = box/plane size, w = cylinder/cone height
        var tubeAndMeshCounts: SIMD4<Float>    // x = tubeRadius, y = Float(meshTriangleCount), z = Float(meshVertexCount), w = 0
    }

    struct GPUParticleVariationData {
        var sizeRestitutionFrictionSpeed: SIMD4<Float> // x = size, y = restitution, z = friction, w = speed
        var color: SIMD4<Float>                        // hue, sat, brightness, alpha
        var angleAngularFrameRate: SIMD4<Float>        // x = angle, y = angularSpeed, z = initialFrame, w = frameRate
    }

    struct GPUParticleSpawnData {
        var seed: UInt32
        var capacity: UInt32
        var sliceStart: UInt32
        var firstSlot: UInt32
        var cursor: UInt32
        var count: UInt32
        var serial: UInt32
        var kill: UInt32
    }

    struct GPUSimulationUniforms {
        var emitterTransform: simd_float4x4
        var simulationToWorld: simd_float4x4
        var worldToSimulation: simd_float4x4
        var previousOriginAndSpinAngle: SIMD4<Float> // xyz = previousEmitterOrigin, w = spinAngle
        var inheritedVelAndDrag: SIMD4<Float>        // xyz = inheritedVelocity, w = drag
        var spinAxisAndTime: SIMD4<Float>            // xyz = spinAxis, w = time
        var velocityAndSpread: SIMD4<Float>          // xyz = base birth velocity, w = velocitySpread
        var gravityAndDelta: SIMD4<Float>            // xyz = gravity, w = deltaTime
        var lifeAndBounce: SIMD4<Float>              // x = lifetimeMin, y = lifetimeMax, z = restitution, w = friction
        var rotationAndStretch: SIMD4<Float>         // x = angle, y = angularSpeed, z = velocityStretch, w = collisionRadius
        var countsAndFlags: SIMD4<UInt32>            // x = colliderCount, y = forceFieldCount, z = diesOnCollision, w = orientationMode
        var extraFlags: SIMD4<UInt32>                // x = collidesWithSceneDepth, y = flocks, z = ordersBirths, w = renderMeshActive
        var flockSpeedAndPad: SIMD4<Float>           // x = minSpeed, y = maxSpeed, z = baseSize, w = 0
        var shape: GPUParticleShapeData
        var variation: GPUParticleVariationData
        var spawn: GPUParticleSpawnData
    }

    struct GPUColliderData {
        var kindAndFlags: SIMD4<UInt32>       // x = kind (1=Plane, 2=Sphere, 3=Box, 4=Capsule), yzw = 0
        var normalAndDistance: SIMD4<Float>   // xyz = plane normal, w = plane distance
        var centerAndRadius: SIMD4<Float>     // xyz = center / capsule start, w = radius
        var endAndPad: SIMD4<Float>           // xyz = capsule end, w = 0
        var halfExtentsAndPad: SIMD4<Float>   // xyz = box halfExtents, w = 0
        var rotation: SIMD4<Float>            // quaternion xyzw
        var velocityAndPad: SIMD4<Float>      // xyz = linear velocity, w = 0
        var angularVelAndPad: SIMD4<Float>    // xyz = angular velocity, w = 0
        var pivotAndPad: SIMD4<Float>         // xyz = pivot, w = 0
    }

    struct GPUForceFieldData {
        var kindAndPath: SIMD4<UInt32>        // x = kind (1=Wind, 2=Attractor, 3=Vortex, 4=Turbulence), yzw = 0
        var params: SIMD4<Float>              // x = strength, y = radius, z = scale, w = speed
        var velocityAndPad: SIMD4<Float>      // xyz = wind velocity, w = 0
        var centerAndPad: SIMD4<Float>        // xyz = center, w = 0
        var axisAndPad: SIMD4<Float>          // xyz = vortex axis, w = 0
    }

    struct GPUFlockData {
        var sliceStart: UInt32
        var capacity: UInt32
        var windowStart: UInt32
        var windowCount: UInt32
        var radius: Float
        var separationRadius: Float
        var separation: Float
        var alignment: Float
        var cohesion: Float
        var maxNeighbors: UInt32
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0
    }

    struct GPUDepthCollisionData {
        var viewProjection: simd_float4x4
        var inverseViewProjection: simd_float4x4
        var cameraPosAndThickness: SIMD4<Float> // xyz = cameraPosition, w = thickness
        var sizeAndFlags: SIMD4<UInt32>         // x = width, y = height, z = enabled, w = reverseZ
    }

    struct GPUParticleSortKeyParams {
        var model: simd_float4x4
        var cameraPositionAndPad: SIMD4<Float>
        var cameraForwardAndPad: SIMD4<Float>
        var counts: SIMD4<UInt32> // x = firstSlot, y = liveCount, z = capacity, w = sliceStart
    }

    struct GPUParticleRadixParams {
        var numElements: UInt32
        var numTiles: UInt32
        var elementsPerTile: UInt32
        var shift: UInt32
    }

    struct GPURenderUniforms {
        var viewProjection: simd_float4x4
        var model: simd_float4x4
        var cameraRightAndStretch: SIMD4<Float>   // xyz = cameraRight, w = velocityStretch
        var cameraUpAndSoftness: SIMD4<Float>     // xyz = cameraUp, w = softness
        var cameraPosAndProjY: SIMD4<Float>       // xyz = cameraPosition, w = projectionScaleY
        var cameraForwardAndSize: SIMD4<Float>    // xyz = cameraForward, w = sizeScale
        var depthUnprojectAndExposure: SIMD4<Float> // xyz = depthUnproject, w = emissiveBoost
        var modeFlags: SIMD4<UInt32>              // x = orientationMode, y = blendMode, z = hasTexture, w = readsSortRecords
        var debugAndDepthFlags: SIMD4<UInt32>     // x = debugMode, y = hasSceneDepth, z = capacity, w = reverseZ
        var debugRangeAndPad: SIMD4<Float>        // x = speedMin, y = speedMax / lifeMax, zw = 0
    }

    struct GPUWireframeUniforms {
        var viewProjection: simd_float4x4
        var color: SIMD4<Float>
    }

    private static let curveSamples = 64
    private static let flockTableSize = 16384

    // MARK: - Live Node Configuration State

    public private(set) var renderMode: RenderMode = .points
    public private(set) var particleMeshPreset: ParticleMeshPreset = .sphere
    public private(set) var capacity: Int = 4096
    public private(set) var birthRate: Double = 800
    public private(set) var burstCount: Int = 0
    public private(set) var emitterShape: EmitterShape = .sphere
    public private(set) var birthLocation: BirthLocation = .volume
    public private(set) var birthDirection: BirthDirection = .normal
    public private(set) var emitterRadius: Double = 0.45
    public private(set) var emitterHeight: Double = 1.0
    public private(set) var emitterSweepDeg: Double = 360.0

    public private(set) var lifetimeMin: Double = 1.5
    public private(set) var lifetimeMax: Double = 3.2
    public private(set) var speed: Double = 1.8
    public private(set) var velocityX: Double = 0.0
    public private(set) var velocityY: Double = 1.4
    public private(set) var velocityZ: Double = 0.0
    public private(set) var velocitySpread: Double = 0.75
    public private(set) var particleSize: Double = 0.014
    public private(set) var particleSizeEnd: Double = 0.2
    public private(set) var sizeVariation: Double = 0.3
    public private(set) var spinSpeed: Double = 0.0
    public private(set) var orientationMode: OrientationMode = .billboard
    public private(set) var velocityStretch: Double = 0.0

    public private(set) var gravityY: Double = -2.2
    public private(set) var drag: Double = 0.35
    public private(set) var turbulenceStrength: Double = 2.8
    public private(set) var turbulenceScale: Double = 1.1
    public private(set) var turbulenceSpeed: Double = 0.8
    public private(set) var vortexStrength: Double = 1.4
    public private(set) var attractorStrength: Double = 0.0
    public private(set) var windX: Double = 0.0
    public private(set) var windY: Double = 0.0
    public private(set) var windZ: Double = 0.0
    public private(set) var windStrength: Double = 0.0

    public private(set) var flockingEnabled: Bool = false
    public private(set) var flockRadius: Double = 0.45
    public private(set) var flockSeparation: Double = 1.8
    public private(set) var flockAlignment: Double = 1.5
    public private(set) var flockCohesion: Double = 1.2

    public private(set) var floorColliderEnabled: Bool = true
    public private(set) var floorY: Double = -1.0
    public private(set) var colliderKind: ColliderKind = .sphere
    public private(set) var colliderX: Double = 0.0
    public private(set) var colliderY: Double = -0.35
    public private(set) var colliderZ: Double = 0.0
    public private(set) var colliderRadius: Double = 0.45
    public private(set) var showCollider: Bool = false
    public private(set) var depthCollisionEnabled: Bool = true
    public private(set) var depthThickness: Double = 0.25
    public private(set) var restitution: Double = 0.65
    public private(set) var friction: Double = 0.2
    public private(set) var collisionRadius: Double = 0.02
    public private(set) var dieOnCollision: Bool = false

    public private(set) var endColorHex: String = "#E8ECF2"
    public private(set) var blendMode: BlendMode = .alpha
    public private(set) var softness: Double = 0.08
    public private(set) var sortParticles: Bool = true
    public private(set) var debugMode: DebugMode = .none
    public private(set) var seed: UInt32 = 42
    public private(set) var isPaused: Bool = false

    private var lastAppliedPointMatRevision: UInt64 = 0
    private var lastAppliedMat3DRevision: UInt64 = 0
    private var hadPointMatOverride: Bool = false
    private var hadMat3DOverride: Bool = false

    // MARK: - GPU Buffers & Compute / Render Pipelines

    public private(set) var particleBuffer: MTLBuffer?
    public private(set) var satinInstanceUniformsBuffer: MTLBuffer?
    private var colorCurveBuffer: MTLBuffer?
    private var sizeCurveBuffer: MTLBuffer?
    private var collidersBuffer: MTLBuffer?
    private var forceFieldsBuffer: MTLBuffer?
    private var emitterTrianglesBuffer: MTLBuffer?
    private var emitterVerticesBuffer: MTLBuffer?
    private var emitterTriangleCount: UInt32 = 0
    private var emitterVertexCount: UInt32 = 0

    // Flocking spatial hash buffers
    private var flockCellCountsBuffer: MTLBuffer?
    private var flockCellStartsBuffer: MTLBuffer?
    private var flockParticleCellsBuffer: MTLBuffer?
    private var flockScatteredOffsetsBuffer: MTLBuffer?
    private var flockSortedOffsetsBuffer: MTLBuffer?
    private var flockSteeringBuffer: MTLBuffer?

    // Radix sort buffers
    private var sortRecordsBufferA: MTLBuffer?
    private var sortRecordsBufferB: MTLBuffer?
    private var sortHistBuffer: MTLBuffer?
    private var sortOffsetBuffer: MTLBuffer?
    private var sortTotalBuffer: MTLBuffer?
    private var sortDigitBaseBuffer: MTLBuffer?

    // Collider wireframe vertex buffer
    private var colliderWireframeBuffer: MTLBuffer?
    private var colliderWireframeVertexCount: Int = 0

    // Pipelines (compiled once per device)
    private let resetPipeline: MTLComputePipelineState
    private let updatePipeline: MTLComputePipelineState
    private let flockClearPipeline: MTLComputePipelineState
    private let flockCountPipeline: MTLComputePipelineState
    private let flockScanPipeline: MTLComputePipelineState
    private let flockScatterPipeline: MTLComputePipelineState
    private let flockSortCellsPipeline: MTLComputePipelineState
    private let flockSteerPipeline: MTLComputePipelineState
    private let buildSortRecordsPipeline: MTLComputePipelineState
    private let radixHistogramPipeline: MTLComputePipelineState
    private let radixScanOffsetsPipeline: MTLComputePipelineState
    private let radixScanDigitBasePipeline: MTLComputePipelineState
    private let radixScatterPipeline: MTLComputePipelineState

    private var spritePipelines: [String: MTLRenderPipelineState] = [:]
    private var wireframePipelines: [String: MTLRenderPipelineState] = [:]
    private let shaderLibrary: MTLLibrary
    private let spriteDepthState: MTLDepthStencilState?
    private let wireframeDepthState: MTLDepthStencilState?
    private let spriteSampler: MTLSamplerState?
    private let fallbackTexture: MTLTexture?

    // Ring cursor & simulation timing
    private var spawnCursor: UInt32 = 0
    private var spawnSerial: UInt32 = 1
    private var spawnAccumulator: Double = 0.0
    private var pendingBurst: Int = 640
    private var needsFullReset: Bool = true
    private var simTime: Double = 0.0
    private var lastWallTick: CFTimeInterval?
    private var masterClockDelta: Double?
    private var masterClockPlaying: Bool = true
    private var lastMasterResetRevision: UInt64 = 0
    private var lastSimulatedFrameRevision: UInt64 = 0
    private var currentFrameTickRevision: UInt64 = 1
    private var previousEmitterOrigin: SIMD3<Float> = .zero
    private var hasPreviousEmitterOrigin: Bool = false

    // Wired geometry inputs
    private var customParticleGeoRevision: UInt64 = 0
    private var emitterMeshRevision: UInt64 = 0
    private var hasWiredEmitterMesh: Bool = false

    public init(id: NodeID, context: RenderContext) throws {
        let lib = try Self.makeShaderLibrary(device: context.device)
        self.shaderLibrary = lib

        func makeCompute(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = lib.makeFunction(name: name) else {
                throw RenderError(description: "Particles3DNode missing kernel '\(name)'")
            }
            return try context.device.makeComputePipelineState(function: fn)
        }

        self.resetPipeline = try makeCompute("resetParticles")
        self.updatePipeline = try makeCompute("updateParticles")
        self.flockClearPipeline = try makeCompute("flockClear")
        self.flockCountPipeline = try makeCompute("flockCount")
        self.flockScanPipeline = try makeCompute("flockScan")
        self.flockScatterPipeline = try makeCompute("flockScatter")
        self.flockSortCellsPipeline = try makeCompute("flockSortCells")
        self.flockSteerPipeline = try makeCompute("flockSteer")
        self.buildSortRecordsPipeline = try makeCompute("buildSortRecords")
        self.radixHistogramPipeline = try makeCompute("radixHistogram")
        self.radixScanOffsetsPipeline = try makeCompute("radixScanOffsets")
        self.radixScanDigitBasePipeline = try makeCompute("radixScanDigitBase")
        self.radixScatterPipeline = try makeCompute("radixScatter")

        let dsd = MTLDepthStencilDescriptor()
        dsd.isDepthWriteEnabled = false
        dsd.depthCompareFunction = .greaterEqual
        self.spriteDepthState = context.device.makeDepthStencilState(descriptor: dsd)

        let wdsd = MTLDepthStencilDescriptor()
        wdsd.isDepthWriteEnabled = false
        wdsd.depthCompareFunction = .greaterEqual
        self.wireframeDepthState = context.device.makeDepthStencilState(descriptor: wdsd)

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        self.spriteSampler = context.device.makeSamplerState(descriptor: sd)

        let ftd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        ftd.usage = [.shaderRead]
        ftd.storageMode = .private
        self.fallbackTexture = context.device.makeTexture(descriptor: ftd)

        let initialMesh = Self.buildPresetMesh(.sphere)
        try super.init(id: id, scene: initialMesh, url: URL(fileURLWithPath: "/procedural/particles3d"), context: context)
        self.autoCenter = false
        self.doubleSided = false
        self.distance = 4.6
        self.baseColorHex = "#E8ECF2"
        self.emissiveHex = "#000000"
        self.emissiveStrength = 0.35
        self.metallic = 0.1
        self.roughness = 0.45

        allocateSimulationBuffers(capacity: capacity)
        updateCurveBuffers()
        updateEmptyEmitterMeshBuffers()
    }

    public override var needsRender: Bool {
        if super.needsRender { return true }
        return !isPaused && masterClockPlaying
    }

    public override var needsStageRender: Bool {
        if super.needsStageRender { return true }
        return !isPaused && masterClockPlaying
    }

    public override var statusBadge: String? {
        let capLabel = capacity >= 1000 ? String(format: "%.1fK", Double(capacity) / 1000.0) : "\(capacity)"
        let shapeLabel = hasWiredEmitterMesh ? "Mesh" : emitterShape.rawValue
        return "Particles · \(renderMode.rawValue) · \(shapeLabel) · \(capLabel)"
    }

    /// True when Satin should render the instanced 3D mesh representation of the particles.
    public var rendersInstancedMeshInSatin: Bool {
        renderMode == .mesh || renderMode == .both
    }

    /// True when the overlay points/sprite pass or collider wireframe pass should run after Satin's opaque pass.
    public var rendersSpriteOrColliderOverlay: Bool {
        renderMode == .points || renderMode == .sprite || renderMode == .both || showCollider
    }

    internal override var wantsInstancingForSatin: Bool {
        true
    }

    public func syncMasterClock(delta: Double?, playing: Bool, resetRevision: UInt64) {
        self.masterClockDelta = delta
        self.masterClockPlaying = playing
        if resetRevision != lastMasterResetRevision {
            lastMasterResetRevision = resetRevision
            triggerReset()
        }
        if playing && !isPaused {
            currentFrameTickRevision &+= 1
            markDirty()
        }
    }

    public func triggerReset() {
        needsFullReset = true
        spawnCursor = 0
        spawnSerial = 1
        spawnAccumulator = 0.0
        pendingBurst = max(burstCount, min(capacity, max(128, Int(birthRate * 0.45))))
        simTime = 0.0
        hasPreviousEmitterOrigin = false
        currentFrameTickRevision &+= 1
        markDirty()
    }

    // MARK: - Geometry Inputs (Particle Mesh & Emitter Surface Mesh)

    public func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)]) {
        if let src = geometries["geometry"] {
            if src.revision != customParticleGeoRevision {
                customParticleGeoRevision = src.revision
                replaceScene(src.scene)
            }
        } else if customParticleGeoRevision != 0 {
            customParticleGeoRevision = 0
            replaceScene(Self.buildPresetMesh(particleMeshPreset))
        }

        if let em = geometries["emitter_mesh"] {
            if em.revision != emitterMeshRevision {
                emitterMeshRevision = em.revision
                hasWiredEmitterMesh = !em.scene.vertices.isEmpty
                uploadEmitterMeshBuffers(from: em.scene)
                markDirty()
            }
        } else if emitterMeshRevision != 0 {
            emitterMeshRevision = 0
            hasWiredEmitterMesh = false
            updateEmptyEmitterMeshBuffers()
            markDirty()
        }
    }

    private static func buildPresetMesh(_ preset: ParticleMeshPreset) -> ModelSceneData {
        var spec = ProceduralMeshBuilder.Spec()
        switch preset {
        case .sphere:
            spec.shape = .sphere
            spec.sphereType = .icosphere
            spec.sphereDetail = 1
            spec.sphereRadius = 1.0
        case .box:
            spec.shape = .box
            spec.boxW = 1.4
            spec.boxH = 1.4
            spec.boxD = 1.4
        case .octahedron:
            spec.shape = .polyhedron
            spec.polySolid = .octahedron
            spec.polyRadius = 1.15
        case .pyramid:
            spec.shape = .cone
            spec.coneRadialSegments = 4
            spec.coneRadius = 1.0
            spec.coneHeight = 1.6
        }
        return ProceduralMeshBuilder.build(spec)
    }

    // MARK: - Buffer Allocation & Curve / Mesh Uploads

    private func allocateSimulationBuffers(capacity newCap: Int) {
        let cap = max(64, min(65_536, newCap))
        self.capacity = cap
        let dev = context.device

        particleBuffer = dev.makeBuffer(
            length: MemoryLayout<GPUParticle>.stride * cap,
            options: .storageModePrivate
        )
        particleBuffer?.label = "KramaParticles.ParticleBuffer"

        satinInstanceUniformsBuffer = dev.makeBuffer(
            length: MemoryLayout<InstanceMatrixUniforms>.stride * cap,
            options: .storageModePrivate
        )
        satinInstanceUniformsBuffer?.label = "KramaParticles.SatinInstanceUniforms"

        // Flocking buffers
        flockCellCountsBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * Self.flockTableSize, options: .storageModePrivate)
        flockCellStartsBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * Self.flockTableSize, options: .storageModePrivate)
        flockParticleCellsBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * cap, options: .storageModePrivate)
        flockScatteredOffsetsBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * cap, options: .storageModePrivate)
        flockSortedOffsetsBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * cap, options: .storageModePrivate)
        flockSteeringBuffer = dev.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride * cap, options: .storageModePrivate)

        // Radix sort buffers (256 elements per tile)
        let numTiles = max(1, (cap + 255) / 256)
        sortRecordsBufferA = dev.makeBuffer(length: MemoryLayout<SIMD2<UInt32>>.stride * cap, options: .storageModePrivate)
        sortRecordsBufferB = dev.makeBuffer(length: MemoryLayout<SIMD2<UInt32>>.stride * cap, options: .storageModePrivate)
        sortHistBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * 256 * numTiles, options: .storageModePrivate)
        sortOffsetBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * 256 * numTiles, options: .storageModePrivate)
        sortTotalBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * 256, options: .storageModePrivate)
        sortDigitBaseBuffer = dev.makeBuffer(length: MemoryLayout<UInt32>.stride * 256, options: .storageModePrivate)

        collidersBuffer = dev.makeBuffer(length: MemoryLayout<GPUColliderData>.stride * 8, options: .storageModeShared)
        forceFieldsBuffer = dev.makeBuffer(length: MemoryLayout<GPUForceFieldData>.stride * 8, options: .storageModeShared)

        triggerReset()
    }

    private func syncMaterialCurvesIfNeeded() {
        let pm = pointMaterialOverride
        let m3 = materialOverride
        let pmChanged = (pm != nil) != hadPointMatOverride || (pm?.revision ?? 0) != lastAppliedPointMatRevision
        let m3Changed = (m3 != nil) != hadMat3DOverride || (m3?.revision ?? 0) != lastAppliedMat3DRevision
        if pmChanged || m3Changed {
            hadPointMatOverride = pm != nil
            hadMat3DOverride = m3 != nil
            lastAppliedPointMatRevision = pm?.revision ?? 0
            lastAppliedMat3DRevision = m3?.revision ?? 0
            updateCurveBuffers()
        }
    }

    private func updateCurveBuffers() {
        let c0: SIMD4<Float>
        let c1: SIMD4<Float>
        let opacityMul: Float
        if let pm = pointMaterialOverride {
            c0 = RenderContext.srgbToLinear4(pm.startColor)
            c1 = RenderContext.srgbToLinear4(pm.endColor)
            opacityMul = pm.opacity
        } else if let m3 = materialOverride {
            let baseLin = RenderContext.srgbToLinear4(m3.baseColor)
            let emLin = RenderContext.srgbToLinear3(m3.emissiveColor) * m3.emissiveStrength
            c0 = SIMD4(baseLin.x + emLin.x, baseLin.y + emLin.y, baseLin.z + emLin.z, baseLin.w)
            c1 = c0
            opacityMul = 1.0
        } else {
            let startRGB = RGBColor(hex: baseColorHex) ?? RGBColor(r: 0.91, g: 0.93, b: 0.95, a: 1.0)
            let endRGB = RGBColor(hex: endColorHex) ?? startRGB
            c0 = RenderContext.srgbToLinear4(SIMD4(Float(startRGB.r), Float(startRGB.g), Float(startRGB.b), Float(startRGB.a)))
            c1 = RenderContext.srgbToLinear4(SIMD4(Float(endRGB.r), Float(endRGB.g), Float(endRGB.b), Float(endRGB.a)))
            opacityMul = 1.0
        }

        var colors: [SIMD4<Float>] = []
        var sizes: [Float] = []
        colors.reserveCapacity(Self.curveSamples)
        sizes.reserveCapacity(Self.curveSamples)

        let baseSz = Float(max(0.002, particleSize))
        let endMult = Float(max(0.0, particleSizeEnd))

        for i in 0..<Self.curveSamples {
            let t = Float(i) / Float(Self.curveSamples - 1)
            // Smooth fade-in over first 8% of life and smooth fade-out over final 25%
            let fadeIn = min(1.0, t / 0.08)
            let fadeOut = min(1.0, (1.0 - t) / 0.25)
            let alpha = fadeIn * fadeOut * opacityMul
            var c = simd_mix(c0, c1, SIMD4<Float>(repeating: t))
            c.w *= alpha
            colors.append(c)

            // Smooth size curve from 0 -> peak -> endMult
            let birthGrow = min(1.0, t / 0.06)
            let lifeScale = (1.0 - t) + endMult * t
            sizes.append(baseSz * birthGrow * lifeScale)
        }

        colorCurveBuffer = colors.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        sizeCurveBuffer = sizes.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
    }

    private func updateEmptyEmitterMeshBuffers() {
        var dummyTri = GPUEmitterMeshTriangle(a: .zero, b: .zero, c: .zero)
        var dummyVert = SIMD4<Float>.zero
        emitterTrianglesBuffer = context.device.makeBuffer(bytes: &dummyTri, length: MemoryLayout<GPUEmitterMeshTriangle>.stride, options: .storageModeShared)
        emitterVerticesBuffer = context.device.makeBuffer(bytes: &dummyVert, length: MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
        emitterTriangleCount = 0
        emitterVertexCount = 0
    }

    private func uploadEmitterMeshBuffers(from meshScene: ModelSceneData) {
        let verts = meshScene.vertices
        guard !verts.isEmpty else {
            updateEmptyEmitterMeshBuffers()
            return
        }
        let maxVerts = min(verts.count, 65_536)
        var gpuVerts: [SIMD4<Float>] = []
        gpuVerts.reserveCapacity(maxVerts)
        for i in 0..<maxVerts {
            let p = verts[i].position
            gpuVerts.append(SIMD4(p.x, p.y, p.z, 1.0))
        }
        emitterVerticesBuffer = gpuVerts.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        emitterVertexCount = UInt32(maxVerts)

        let idx = meshScene.indices
        let triCount = min(idx.count / 3, 65_536)
        guard triCount > 0 else {
            var dummyTri = GPUEmitterMeshTriangle(a: .zero, b: .zero, c: .zero)
            emitterTrianglesBuffer = context.device.makeBuffer(bytes: &dummyTri, length: MemoryLayout<GPUEmitterMeshTriangle>.stride, options: .storageModeShared)
            emitterTriangleCount = 0
            return
        }

        var tris: [GPUEmitterMeshTriangle] = []
        tris.reserveCapacity(triCount)
        var cumulativeAreas: [Float] = []
        cumulativeAreas.reserveCapacity(triCount)
        var totalArea: Float = 0

        for t in 0..<triCount {
            let i0 = Int(idx[t * 3])
            let i1 = Int(idx[t * 3 + 1])
            let i2 = Int(idx[t * 3 + 2])
            guard i0 < verts.count, i1 < verts.count, i2 < verts.count else { continue }
            let a = SIMD3<Float>(verts[i0].position.x, verts[i0].position.y, verts[i0].position.z)
            let b = SIMD3<Float>(verts[i1].position.x, verts[i1].position.y, verts[i1].position.z)
            let c = SIMD3<Float>(verts[i2].position.x, verts[i2].position.y, verts[i2].position.z)
            let area = max(1e-7, 0.5 * simd_length(simd_cross(b - a, c - a)))
            totalArea += area
            cumulativeAreas.append(totalArea)
            tris.append(GPUEmitterMeshTriangle(
                a: SIMD4(a.x, a.y, a.z, 0),
                b: SIMD4(b.x, b.y, b.z, 0),
                c: SIMD4(c.x, c.y, c.z, 0)
            ))
        }

        guard !tris.isEmpty, totalArea > 0 else {
            updateEmptyEmitterMeshBuffers()
            return
        }
        for i in 0..<tris.count {
            tris[i].a.w = cumulativeAreas[i] / totalArea
        }
        emitterTrianglesBuffer = tris.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        emitterTriangleCount = UInt32(tris.count)
    }

    // MARK: - GPU Compute Simulation Step (Ported from Simulation.metal & Flocking.metal)

    /// Encodes the GPU particle simulation pass (`flock*` + `updateParticles` + optional `ParticleSort`) onto `commandBuffer`.
    /// Guarded by `lastSimulatedFrameRevision` so when both preview and Stage render in the same frame, simulation steps once.
    public func encodeSimulation(
        on commandBuffer: MTLCommandBuffer,
        applyModelTranslation: Bool = true,
        sceneDepthTexture: MTLTexture? = nil,
        cameraViewProjection: simd_float4x4 = matrix_identity_float4x4,
        cameraPosition: SIMD3<Float> = SIMD3(0, 0, 3.2),
        reverseZ: Bool = true
    ) {
        guard let pBuf = particleBuffer,
              let instBuf = satinInstanceUniformsBuffer,
              let colBuf = collidersBuffer,
              let ffBuf = forceFieldsBuffer,
              let triBuf = emitterTrianglesBuffer,
              let vertBuf = emitterVerticesBuffer,
              let szBuf = sizeCurveBuffer,
              let steerBuf = flockSteeringBuffer else { return }

        let now = CACurrentMediaTime()
        let rawDt: Double
        if let mcDelta = masterClockDelta {
            if !needsFullReset && (isPaused || !masterClockPlaying || lastSimulatedFrameRevision == currentFrameTickRevision) {
                return
            }
            lastSimulatedFrameRevision = currentFrameTickRevision
            rawDt = mcDelta
        } else {
            if !needsFullReset {
                if isPaused || !masterClockPlaying {
                    return
                }
                if let prev = lastWallTick, (now - prev) < 0.002 {
                    return
                }
            }
            if let prev = lastWallTick {
                rawDt = min(max(now - prev, 1.0 / 240.0), 1.0 / 15.0)
            } else {
                rawDt = 1.0 / 60.0
            }
        }
        lastWallTick = now

        let dt = Float((isPaused || !masterClockPlaying) && !needsFullReset ? 0.0 : min(max(rawDt, 0.0), 0.1))
        simTime += Double(dt)

        // 1. Update Colliders buffer
        var activeColliders: [GPUColliderData] = []
        if floorColliderEnabled {
            activeColliders.append(GPUColliderData(
                kindAndFlags: SIMD4(1, 0, 0, 0), // Plane
                normalAndDistance: SIMD4(0, 1, 0, Float(floorY)),
                centerAndRadius: .zero,
                endAndPad: .zero,
                halfExtentsAndPad: .zero,
                rotation: SIMD4(0, 0, 0, 1),
                velocityAndPad: .zero,
                angularVelAndPad: .zero,
                pivotAndPad: .zero
            ))
        }
        if colliderKind != .none {
            let center = SIMD3<Float>(Float(colliderX), Float(colliderY), Float(colliderZ))
            let r = Float(max(0.02, colliderRadius))
            activeColliders.append(GPUColliderData(
                kindAndFlags: SIMD4(colliderKind.rawKind, 0, 0, 0),
                normalAndDistance: SIMD4(0, 1, 0, 0),
                centerAndRadius: SIMD4(center.x, center.y, center.z, r),
                endAndPad: SIMD4(center.x, center.y + r * 1.2, center.z, 0),
                halfExtentsAndPad: SIMD4(r, r, r, 0),
                rotation: SIMD4(0, 0, 0, 1),
                velocityAndPad: .zero,
                angularVelAndPad: .zero,
                pivotAndPad: SIMD4(center.x, center.y, center.z, 0)
            ))
        }
        if !activeColliders.isEmpty {
            _ = activeColliders.withUnsafeBytes { ptr in
                memcpy(colBuf.contents(), ptr.baseAddress!, min(ptr.count, colBuf.length))
            }
        }

        // 2. Update ForceFields buffer (Turbulence Curl Noise, Vortex, Attractor, Wind)
        var activeFields: [GPUForceFieldData] = []
        if turbulenceStrength > 0.001 {
            activeFields.append(GPUForceFieldData(
                kindAndPath: SIMD4(4, 0, 0, 0), // Turbulence (analytic curlNoise)
                params: SIMD4(Float(turbulenceStrength), 0, Float(max(0.01, turbulenceScale)), Float(turbulenceSpeed)),
                velocityAndPad: .zero,
                centerAndPad: .zero,
                axisAndPad: SIMD4(0, 1, 0, 0)
            ))
        }
        if abs(vortexStrength) > 0.001 {
            activeFields.append(GPUForceFieldData(
                kindAndPath: SIMD4(3, 0, 0, 0), // Vortex
                params: SIMD4(Float(vortexStrength), 0, 0, 0),
                velocityAndPad: .zero,
                centerAndPad: SIMD4(Float(posX), Float(posY), Float(posZ), 0),
                axisAndPad: SIMD4(0, 1, 0, 0)
            ))
        }
        if abs(attractorStrength) > 0.001 {
            activeFields.append(GPUForceFieldData(
                kindAndPath: SIMD4(2, 0, 0, 0), // Attractor
                params: SIMD4(Float(attractorStrength), 0, 0, 0),
                velocityAndPad: .zero,
                centerAndPad: SIMD4(Float(colliderX), Float(colliderY), Float(colliderZ), 0),
                axisAndPad: SIMD4(0, 1, 0, 0)
            ))
        }
        if windStrength > 0.001 {
            activeFields.append(GPUForceFieldData(
                kindAndPath: SIMD4(1, 0, 0, 0), // Wind
                params: SIMD4(Float(windStrength), 0, 0, 0),
                velocityAndPad: SIMD4(Float(windX), Float(windY), Float(windZ), 0),
                centerAndPad: .zero,
                axisAndPad: .zero
            ))
        }
        if !activeFields.isEmpty {
            _ = activeFields.withUnsafeBytes { ptr in
                memcpy(ffBuf.contents(), ptr.baseAddress!, min(ptr.count, ffBuf.length))
            }
        }

        // 3. Calculate spawn count for this step
        let capU = UInt32(capacity)
        var stepSpawnCount: UInt32 = 0
        if needsFullReset {
            let initialBurst = max(pendingBurst, min(capacity, max(128, Int(birthRate * 0.5))))
            stepSpawnCount = UInt32(min(capacity, initialBurst))
            pendingBurst = 0
        } else if dt > 0 {
            spawnAccumulator += birthRate * Double(dt) + Double(pendingBurst)
            pendingBurst = 0
            let whole = min(capacity, Int(floor(spawnAccumulator)))
            if whole > 0 {
                stepSpawnCount = UInt32(whole)
                spawnAccumulator -= Double(whole)
            }
        }

        let currentCursor = spawnCursor
        let currentSerial = spawnSerial
        spawnCursor = (spawnCursor + stepSpawnCount) % capU
        spawnSerial &+= stepSpawnCount

        // 4. Build SimulationUniforms
        let emitterMat = normalizedModelMatrix(includeTransform: true, includeTranslation: applyModelTranslation)
        let currentOrigin = SIMD3<Float>(emitterMat.columns.3.x, emitterMat.columns.3.y, emitterMat.columns.3.z)
        let prevOrigin = hasPreviousEmitterOrigin ? previousEmitterOrigin : currentOrigin
        previousEmitterOrigin = currentOrigin
        hasPreviousEmitterOrigin = true

        let effectiveShapeKind: UInt32 = (hasWiredEmitterMesh && emitterVertexCount > 0)
            ? EmitterShape.mesh.rawKind
            : emitterShape.rawKind
        let sweepRad = Float(min(max(emitterSweepDeg, 1.0), 360.0) * .pi / 180.0)
        let r = Float(max(0.0, emitterRadius))
        let h = Float(max(0.0, emitterHeight))

        let rawVel = SIMD3<Float>(Float(velocityX), Float(velocityY), Float(velocityZ))
        let velDir = simd_length_squared(rawVel) > 1e-6 ? simd_normalize(rawVel) : SIMD3<Float>(0, 1, 0)
        let baseVel = velDir * Float(speed)

        let lMin = Float(max(0.05, min(lifetimeMin, lifetimeMax)))
        let lMax = max(lMin, Float(max(lifetimeMin, lifetimeMax)))

        // In Mesh/Both mode Satin writes the particles' own geometry into `sceneDepthTexture`, so only sample
        // the shared stage depth buffer in Sprite mode (where particles don't write depth) or from a wired `depth` input.
        let depthTex = currentWiredTextures["depth"] ?? (rendersInstancedMeshInSatin ? nil : sceneDepthTexture)
        let depthEnabled: UInt32 = (depthCollisionEnabled && depthTex != nil) ? 1 : 0

        var simUniforms = GPUSimulationUniforms(
            emitterTransform: emitterMat,
            simulationToWorld: matrix_identity_float4x4,
            worldToSimulation: matrix_identity_float4x4,
            previousOriginAndSpinAngle: SIMD4(prevOrigin.x, prevOrigin.y, prevOrigin.z, 0.0),
            inheritedVelAndDrag: SIMD4(0, 0, 0, Float(max(0.0, drag))),
            spinAxisAndTime: SIMD4(0, 1, 0, Float(simTime)),
            velocityAndSpread: SIMD4(baseVel.x, baseVel.y, baseVel.z, Float(max(0.0, velocitySpread))),
            gravityAndDelta: SIMD4(0.0, Float(gravityY), 0.0, needsFullReset ? max(dt, 1.0 / 30.0) : dt),
            lifeAndBounce: SIMD4(lMin, lMax, Float(max(0.0, restitution)), Float(min(max(friction, 0.0), 1.0))),
            rotationAndStretch: SIMD4(0.0, Float(spinSpeed), Float(max(0.0, velocityStretch)), Float(max(0.0, collisionRadius))),
            countsAndFlags: SIMD4(
                UInt32(activeColliders.count),
                UInt32(activeFields.count),
                dieOnCollision ? 1 : 0,
                orientationMode.rawKind
            ),
            extraFlags: SIMD4(
                depthEnabled,
                flockingEnabled ? 1 : 0,
                0,
                rendersInstancedMeshInSatin ? 1 : 0
            ),
            flockSpeedAndPad: SIMD4(0.2, Float(max(4.0, speed * 3.0)), Float(max(0.005, particleSize)), 0.0),
            shape: GPUParticleShapeData(
                kind: effectiveShapeKind,
                birthLocation: birthLocation.rawKind,
                birthDirection: birthDirection.rawKind,
                sweep: sweepRad,
                centerAndRadius: SIMD4(0, 0, 0, r),
                sizeAndHeight: SIMD4(r * 2.0, r * 2.0, r * 2.0, h),
                tubeAndMeshCounts: SIMD4(r * 0.35, Float(emitterTriangleCount), Float(emitterVertexCount), 0)
            ),
            variation: GPUParticleVariationData(
                sizeRestitutionFrictionSpeed: SIMD4(Float(min(max(sizeVariation, 0.0), 0.95)), 0.08, 0.05, Float(speed * 0.2)),
                color: SIMD4(0.04, 0.08, 0.1, 0.0),
                angleAngularFrameRate: SIMD4(.pi, Float(abs(spinSpeed) * 0.5), 0, 0)
            ),
            spawn: GPUParticleSpawnData(
                seed: seed,
                capacity: capU,
                sliceStart: 0,
                firstSlot: 0,
                cursor: currentCursor,
                count: stepSpawnCount,
                serial: currentSerial,
                kill: needsFullReset ? 1 : 0
            )
        )

        var depthData = GPUDepthCollisionData(
            viewProjection: cameraViewProjection,
            inverseViewProjection: cameraViewProjection.inverse,
            cameraPosAndThickness: SIMD4(cameraPosition.x, cameraPosition.y, cameraPosition.z, Float(max(0.02, depthThickness))),
            sizeAndFlags: SIMD4(
                UInt32(depthTex?.width ?? 1),
                UInt32(depthTex?.height ?? 1),
                depthEnabled,
                reverseZ ? 1 : 0
            )
        )

        guard let computeEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        computeEncoder.label = "KramaParticles.SimulationCompute"

        // Optional Boids Flocking pass (Flocking.metal) before updateParticles
        if flockingEnabled && !needsFullReset,
           let cCounts = flockCellCountsBuffer,
           let cStarts = flockCellStartsBuffer,
           let pCells = flockParticleCellsBuffer,
           let scat = flockScatteredOffsetsBuffer,
           let sorted = flockSortedOffsetsBuffer {
            var flockData = GPUFlockData(
                sliceStart: 0,
                capacity: capU,
                windowStart: 0,
                windowCount: capU,
                radius: Float(max(0.05, flockRadius)),
                separationRadius: Float(max(0.025, flockRadius * 0.55)),
                separation: Float(flockSeparation),
                alignment: Float(flockAlignment),
                cohesion: Float(flockCohesion),
                maxNeighbors: 32
            )

            computeEncoder.setComputePipelineState(flockClearPipeline)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 0)
            Self.dispatch1D(encoder: computeEncoder, pipeline: flockClearPipeline, count: Self.flockTableSize)

            computeEncoder.setComputePipelineState(flockCountPipeline)
            computeEncoder.setBuffer(pBuf, offset: 0, index: 0)
            computeEncoder.setBytes(&flockData, length: MemoryLayout<GPUFlockData>.stride, index: 1)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 2)
            computeEncoder.setBuffer(pCells, offset: 0, index: 3)
            Self.dispatch1D(encoder: computeEncoder, pipeline: flockCountPipeline, count: capacity)

            computeEncoder.setComputePipelineState(flockScanPipeline)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 0)
            computeEncoder.setBuffer(cStarts, offset: 0, index: 1)
            computeEncoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

            computeEncoder.setComputePipelineState(flockScatterPipeline)
            computeEncoder.setBytes(&flockData, length: MemoryLayout<GPUFlockData>.stride, index: 0)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 1)
            computeEncoder.setBuffer(pCells, offset: 0, index: 2)
            computeEncoder.setBuffer(scat, offset: 0, index: 3)
            Self.dispatch1D(encoder: computeEncoder, pipeline: flockScatterPipeline, count: capacity)

            computeEncoder.setComputePipelineState(flockSortCellsPipeline)
            computeEncoder.setBytes(&flockData, length: MemoryLayout<GPUFlockData>.stride, index: 0)
            computeEncoder.setBuffer(cStarts, offset: 0, index: 1)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 2)
            computeEncoder.setBuffer(pCells, offset: 0, index: 3)
            computeEncoder.setBuffer(scat, offset: 0, index: 4)
            computeEncoder.setBuffer(sorted, offset: 0, index: 5)
            Self.dispatch1D(encoder: computeEncoder, pipeline: flockSortCellsPipeline, count: capacity)

            computeEncoder.setComputePipelineState(flockSteerPipeline)
            computeEncoder.setBuffer(pBuf, offset: 0, index: 0)
            computeEncoder.setBytes(&flockData, length: MemoryLayout<GPUFlockData>.stride, index: 1)
            computeEncoder.setBuffer(cStarts, offset: 0, index: 2)
            computeEncoder.setBuffer(cCounts, offset: 0, index: 3)
            computeEncoder.setBuffer(sorted, offset: 0, index: 4)
            computeEncoder.setBuffer(steerBuf, offset: 0, index: 5)
            Self.dispatch1D(encoder: computeEncoder, pipeline: flockSteerPipeline, count: capacity)
        }

        // Main Simulation Update Kernel (Simulation.metal)
        computeEncoder.setComputePipelineState(updatePipeline)
        computeEncoder.setBuffer(pBuf, offset: 0, index: 0)
        computeEncoder.setBytes(&simUniforms, length: MemoryLayout<GPUSimulationUniforms>.stride, index: 1)
        computeEncoder.setBuffer(colBuf, offset: 0, index: 2)
        computeEncoder.setBuffer(ffBuf, offset: 0, index: 3)
        computeEncoder.setBuffer(triBuf, offset: 0, index: 4)
        computeEncoder.setBuffer(vertBuf, offset: 0, index: 5)
        computeEncoder.setBytes(&depthData, length: MemoryLayout<GPUDepthCollisionData>.stride, index: 6)
        computeEncoder.setBuffer(steerBuf, offset: 0, index: 7)
        computeEncoder.setBuffer(instBuf, offset: 0, index: 8)
        computeEncoder.setBuffer(szBuf, offset: 0, index: 9)
        computeEncoder.setTexture(depthTex ?? fallbackTexture, index: 0)
        Self.dispatch1D(encoder: computeEncoder, pipeline: updatePipeline, count: capacity)

        computeEncoder.endEncoding()
        needsFullReset = false
    }

    private static func dispatch1D(encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, count: Int) {
        guard count > 0 else { return }
        let w = min(max(1, pipeline.maxTotalThreadsPerThreadgroup), 256)
        let groups = (count + w - 1) / w
        encoder.dispatchThreadgroups(
            MTLSize(width: groups, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1)
        )
    }

    // MARK: - Sprite & Collider Overlay Pass (Ported from ParticleSort.metal, Rendering.metal, Colliders.metal)

    public func encodeOverlayPass(
        on commandBuffer: MTLCommandBuffer,
        colorTarget: MTLTexture,
        depthTexture: MTLTexture?,
        viewport: MTLViewport,
        viewProjection: simd_float4x4,
        cameraPosition: SIMD3<Float>,
        cameraRight: SIMD3<Float>,
        cameraUp: SIMD3<Float>,
        cameraForward: SIMD3<Float>,
        projectionScaleY: Float,
        nearZ: Float,
        farZ: Float
    ) {
        syncMaterialCurvesIfNeeded()
        guard rendersSpriteOrColliderOverlay,
              let pBuf = particleBuffer,
              let colCurveBuf = colorCurveBuffer,
              let szCurveBuf = sizeCurveBuffer,
              let sortA = sortRecordsBufferA,
              let sortB = sortRecordsBufferB else { return }

        let pm = pointMaterialOverride
        let m3 = materialOverride
        let effectiveBlend: BlendMode = {
            if let pm {
                switch pm.blendMode {
                case .alpha: return .alpha
                case .additive: return .additive
                case .screen: return .screen
                case .opaque: return .opaque
                }
            }
            return blendMode
        }()
        let effectiveSort = pm?.sortParticles ?? sortParticles
        let effectiveSoftness = pm?.softness ?? Float(max(0.0, softness))
        let effectiveSizeScale = pm?.sizeScale ?? 1.0
        let effectiveEdgeSoftness = pm?.edgeSoftness ?? 0.28
        let effectiveGlow: Float = {
            if let pm { return max(0.0, 0.65 + pm.glow * 0.55) }
            if let m3 { return max(0.2, 1.0 + m3.emissiveStrength * 0.35) }
            return Float(1.0 + max(0.0, emissiveStrength) * 0.45)
        }()

        let sampleCount = max(1, colorTarget.sampleCount)
        let colorFormat = colorTarget.pixelFormat
        let depthFormat = depthTexture?.pixelFormat ?? .invalid

        // 1. Back-to-front GPU Radix Sort (ParticleSort.metal) when Points/Sprite rendering & sort enabled
        let wantsSprites = (renderMode == .points || renderMode == .sprite || renderMode == .both)
        let runSort = wantsSprites && effectiveSort && effectiveBlend != .additive
        if runSort,
           let histBuf = sortHistBuffer,
           let offBuf = sortOffsetBuffer,
           let totBuf = sortTotalBuffer,
           let baseBuf = sortDigitBaseBuffer,
           let ce = commandBuffer.makeComputeCommandEncoder() {
            ce.label = "KramaParticles.RadixSort"
            var keyParams = GPUParticleSortKeyParams(
                model: matrix_identity_float4x4,
                cameraPositionAndPad: SIMD4(cameraPosition.x, cameraPosition.y, cameraPosition.z, 0),
                cameraForwardAndPad: SIMD4(cameraForward.x, cameraForward.y, cameraForward.z, 0),
                counts: SIMD4(0, UInt32(capacity), UInt32(capacity), 0)
            )
            ce.setComputePipelineState(buildSortRecordsPipeline)
            ce.setBuffer(pBuf, offset: 0, index: 0)
            ce.setBuffer(sortA, offset: 0, index: 1)
            ce.setBytes(&keyParams, length: MemoryLayout<GPUParticleSortKeyParams>.stride, index: 2)
            Self.dispatch1D(encoder: ce, pipeline: buildSortRecordsPipeline, count: capacity)

            let elemsPerTile: UInt32 = 256
            let numTiles = UInt32(max(1, (capacity + 255) / 256))
            for pass in 0..<2 {
                var rParams = GPUParticleRadixParams(
                    numElements: UInt32(capacity),
                    numTiles: numTiles,
                    elementsPerTile: elemsPerTile,
                    shift: UInt32(pass * 8)
                )
                let src = (pass == 0) ? sortA : sortB
                let dst = (pass == 0) ? sortB : sortA

                ce.setComputePipelineState(radixHistogramPipeline)
                ce.setBuffer(src, offset: 0, index: 0)
                ce.setBuffer(histBuf, offset: 0, index: 1)
                ce.setBytes(&rParams, length: MemoryLayout<GPUParticleRadixParams>.stride, index: 2)
                ce.dispatchThreadgroups(
                    MTLSize(width: Int(numTiles), height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                ce.setComputePipelineState(radixScanOffsetsPipeline)
                ce.setBuffer(histBuf, offset: 0, index: 0)
                ce.setBuffer(offBuf, offset: 0, index: 1)
                ce.setBuffer(totBuf, offset: 0, index: 2)
                ce.setBytes(&rParams, length: MemoryLayout<GPUParticleRadixParams>.stride, index: 3)
                ce.dispatchThreadgroups(
                    MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                ce.setComputePipelineState(radixScanDigitBasePipeline)
                ce.setBuffer(totBuf, offset: 0, index: 0)
                ce.setBuffer(baseBuf, offset: 0, index: 1)
                ce.dispatchThreadgroups(
                    MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1)
                )

                ce.setComputePipelineState(radixScatterPipeline)
                ce.setBuffer(src, offset: 0, index: 0)
                ce.setBuffer(dst, offset: 0, index: 1)
                ce.setBuffer(offBuf, offset: 0, index: 2)
                ce.setBuffer(baseBuf, offset: 0, index: 3)
                ce.setBytes(&rParams, length: MemoryLayout<GPUParticleRadixParams>.stride, index: 4)
                ce.dispatchThreadgroups(
                    MTLSize(width: Int(numTiles), height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )
            }
            ce.endEncoding()
        }

        // 2. Render Sprites and/or Collider Wireframes directly into the HDR target
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = colorTarget
        rpd.colorAttachments[0].loadAction = .load
        rpd.colorAttachments[0].storeAction = .store
        if let depthTexture, depthTexture.sampleCount == sampleCount {
            rpd.depthAttachment.texture = depthTexture
            rpd.depthAttachment.loadAction = .load
            rpd.depthAttachment.storeAction = .store
        }

        guard let re = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        re.label = "KramaParticles.OverlayRender"
        re.setViewport(viewport)

        if wantsSprites,
           let pipeline = spritePipeline(colorFormat: colorFormat, depthFormat: depthTexture?.sampleCount == sampleCount ? depthFormat : .invalid, sampleCount: sampleCount, blend: effectiveBlend) {
            re.setRenderPipelineState(pipeline)
            if depthTexture?.sampleCount == sampleCount, let dss = spriteDepthState {
                re.setDepthStencilState(dss)
            }
            re.setCullMode(.none)
            if debugMode == .wireframe {
                re.setTriangleFillMode(.lines)
            }

            let spriteTex = pm?.spriteTexture ?? m3?.maps["baseColor"] ?? currentWiredTextures["sprite"] ?? currentWiredTextures["baseColor"]
            // Reverse-Z depth unproject coefficients for soft particles
            let unproject = SIMD3<Float>(
                farZ / max(farZ - nearZ, 1e-4),
                (farZ * nearZ) / max(farZ - nearZ, 1e-4),
                1.0
            )

            // modeFlags.z: 0 = soft sprite, 1 = custom wired sprite texture, 2 = Circle, 3 = Ring, 4 = Square, 5 = Star
            let spriteShapeMode: UInt32
            if spriteTex != nil {
                spriteShapeMode = 1
            } else if let pm {
                spriteShapeMode = pm.shape.rawKind
            } else {
                spriteShapeMode = (renderMode == .points) ? 2 : 0
            }
            var rUniforms = GPURenderUniforms(
                viewProjection: viewProjection,
                model: matrix_identity_float4x4,
                cameraRightAndStretch: SIMD4(cameraRight.x, cameraRight.y, cameraRight.z, Float(max(0.0, velocityStretch))),
                cameraUpAndSoftness: SIMD4(cameraUp.x, cameraUp.y, cameraUp.z, effectiveSoftness),
                cameraPosAndProjY: SIMD4(cameraPosition.x, cameraPosition.y, cameraPosition.z, max(0.1, projectionScaleY)),
                cameraForwardAndSize: SIMD4(cameraForward.x, cameraForward.y, cameraForward.z, effectiveSizeScale),
                depthUnprojectAndExposure: SIMD4(unproject.x, unproject.y, unproject.z, effectiveGlow),
                modeFlags: SIMD4(
                    orientationMode.rawKind,
                    effectiveBlend.rawKind,
                    spriteShapeMode,
                    runSort ? 1 : 0
                ),
                debugAndDepthFlags: SIMD4(
                    debugMode.rawKind,
                    (depthTexture != nil && depthTexture?.sampleCount == 1) ? 1 : 0,
                    UInt32(capacity),
                    1
                ),
                debugRangeAndPad: SIMD4(0.0, Float(max(1.0, speed * 2.5)), effectiveEdgeSoftness, 0)
            )

            re.setVertexBuffer(pBuf, offset: 0, index: 0)
            re.setVertexBytes(&rUniforms, length: MemoryLayout<GPURenderUniforms>.stride, index: 1)
            re.setVertexBuffer(colCurveBuf, offset: 0, index: 2)
            re.setVertexBuffer(szCurveBuf, offset: 0, index: 3)
            re.setVertexBuffer(sortA, offset: 0, index: 4)

            re.setFragmentBytes(&rUniforms, length: MemoryLayout<GPURenderUniforms>.stride, index: 0)
            re.setFragmentTexture(spriteTex ?? fallbackTexture, index: 0)
            re.setFragmentTexture((depthTexture?.sampleCount == 1 ? depthTexture : nil) ?? fallbackTexture, index: 1)
            if let s = spriteSampler {
                re.setFragmentSamplerState(s, index: 0)
            }
            re.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: capacity)
            re.setTriangleFillMode(.fill)
        }

        if showCollider {
            updateColliderWireframeBuffer()
            if colliderWireframeVertexCount > 0,
               let wfBuf = colliderWireframeBuffer,
               let wfPipe = wireframePipeline(colorFormat: colorFormat, depthFormat: depthTexture?.sampleCount == sampleCount ? depthFormat : .invalid, sampleCount: sampleCount) {
                re.setRenderPipelineState(wfPipe)
                if depthTexture?.sampleCount == sampleCount, let dss = wireframeDepthState {
                    re.setDepthStencilState(dss)
                }
                var wfUniforms = GPUWireframeUniforms(
                    viewProjection: viewProjection,
                    color: SIMD4(0.25, 0.92, 0.65, 0.85)
                )
                re.setVertexBuffer(wfBuf, offset: 0, index: 0)
                re.setVertexBytes(&wfUniforms, length: MemoryLayout<GPUWireframeUniforms>.stride, index: 1)
                re.setFragmentBytes(&wfUniforms, length: MemoryLayout<GPUWireframeUniforms>.stride, index: 0)
                re.drawPrimitives(type: .line, vertexStart: 0, vertexCount: colliderWireframeVertexCount)
            }
        }

        re.endEncoding()
    }

    private func spritePipeline(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int, blend: BlendMode) -> MTLRenderPipelineState? {
        let key = "sprite:\(colorFormat.rawValue):\(depthFormat.rawValue):\(sampleCount):\(blend.rawValue)"
        if let cached = spritePipelines[key] { return cached }
        guard let vf = shaderLibrary.makeFunction(name: "particleVertex"),
              let ff = shaderLibrary.makeFunction(name: "particleFragment") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "KramaParticles.SpritePipeline"
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.rasterSampleCount = sampleCount
        desc.depthAttachmentPixelFormat = depthFormat
        guard let att = desc.colorAttachments[0] else { return nil }
        att.pixelFormat = colorFormat
        switch blend {
        case .opaque:
            att.isBlendingEnabled = false
        case .alpha:
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .additive:
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .one
        case .screen:
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceColor
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        guard let pipe = try? context.device.makeRenderPipelineState(descriptor: desc) else { return nil }
        spritePipelines[key] = pipe
        return pipe
    }

    private func wireframePipeline(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) -> MTLRenderPipelineState? {
        let key = "wf:\(colorFormat.rawValue):\(depthFormat.rawValue):\(sampleCount)"
        if let cached = wireframePipelines[key] { return cached }
        guard let vf = shaderLibrary.makeFunction(name: "wireframeVertex"),
              let ff = shaderLibrary.makeFunction(name: "wireframeFragment") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "KramaParticles.ColliderWireframe"
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.rasterSampleCount = sampleCount
        desc.depthAttachmentPixelFormat = depthFormat
        if let att = desc.colorAttachments[0] {
            att.pixelFormat = colorFormat
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        guard let pipe = try? context.device.makeRenderPipelineState(descriptor: desc) else { return nil }
        wireframePipelines[key] = pipe
        return pipe
    }

    private func updateColliderWireframeBuffer() {
        var lines: [SIMD4<Float>] = []
        func addLine(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            lines.append(SIMD4(a.x, a.y, a.z, 1))
            lines.append(SIMD4(b.x, b.y, b.z, 1))
        }
        if floorColliderEnabled {
            let y = Float(floorY)
            let ext: Float = 2.0
            for i in -4...4 {
                let t = Float(i) * 0.5
                addLine(SIMD3(-ext, y, t), SIMD3(ext, y, t))
                addLine(SIMD3(t, y, -ext), SIMD3(t, y, ext))
            }
        }
        let c = SIMD3<Float>(Float(colliderX), Float(colliderY), Float(colliderZ))
        let r = Float(max(0.05, colliderRadius))
        switch colliderKind {
        case .none:
            break
        case .sphere, .capsule:
            let segs = 24
            for ring in 0..<3 {
                for i in 0..<segs {
                    let a0 = Float(i) / Float(segs) * 2.0 * .pi
                    let a1 = Float(i + 1) / Float(segs) * 2.0 * .pi
                    let p0: SIMD3<Float>
                    let p1: SIMD3<Float>
                    if ring == 0 {
                        p0 = c + SIMD3(cos(a0) * r, sin(a0) * r, 0)
                        p1 = c + SIMD3(cos(a1) * r, sin(a1) * r, 0)
                    } else if ring == 1 {
                        p0 = c + SIMD3(cos(a0) * r, 0, sin(a0) * r)
                        p1 = c + SIMD3(cos(a1) * r, 0, sin(a1) * r)
                    } else {
                        p0 = c + SIMD3(0, cos(a0) * r, sin(a0) * r)
                        p1 = c + SIMD3(0, cos(a1) * r, sin(a1) * r)
                    }
                    addLine(p0, p1)
                }
            }
        case .box:
            let corners: [SIMD3<Float>] = [
                c + SIMD3(-r, -r, -r), c + SIMD3(r, -r, -r), c + SIMD3(r, r, -r), c + SIMD3(-r, r, -r),
                c + SIMD3(-r, -r, r),  c + SIMD3(r, -r, r),  c + SIMD3(r, r, r),  c + SIMD3(-r, r, r),
            ]
            let edges = [(0,1),(1,2),(2,3),(3,0),(4,5),(5,6),(6,7),(7,4),(0,4),(1,5),(2,6),(3,7)]
            for (u, v) in edges { addLine(corners[u], corners[v]) }
        }
        colliderWireframeVertexCount = lines.count
        guard !lines.isEmpty else { return }
        colliderWireframeBuffer = lines.withUnsafeBytes {
            context.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
    }

    // MARK: - Inspector Parameters

    public override var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            // Emitter
            ParamSpec("render_mode", .choice(RenderMode.allCases.map(\.rawValue)),
                      "Render particles as Satin PBR instanced 3D meshes, soft GPU billboards, or both", group: "Emitter"),
            ParamSpec("particle_mesh", .choice(ParticleMeshPreset.allCases.map(\.rawValue)),
                      "Built-in 3D particle shape when no geometry input is wired", group: "Emitter"),
            ParamSpec("capacity", .number(64...65536), "Maximum live particle ring capacity (64 to 65,536)", group: "Emitter", step: 64),
            ParamSpec("birth_rate", .number(0...10000), "Particles spawned per second", group: "Emitter", step: 10),
            ParamSpec("burst_count", .number(0...10000), "Burst particles emitted on reset", group: "Emitter", step: 10),
            ParamSpec("emitter_shape", .choice(EmitterShape.allCases.map(\.rawValue)),
                      "Emitter spawn shape (or Mesh when emitter_mesh is wired)", group: "Emitter"),
            ParamSpec("birth_location", .choice(BirthLocation.allCases.map(\.rawValue)),
                      "Spawn inside shape Volume, on Surface, or on Vertices", group: "Emitter"),
            ParamSpec("birth_direction", .choice(BirthDirection.allCases.map(\.rawValue)),
                      "Initial velocity direction: outward Normal, Velocity vector, or spinning Tangent", group: "Emitter"),
            ParamSpec("emitter_radius", .number(0.0...20.0), "Emitter shape radius / box half-extent", group: "Emitter", step: 0.05),
            ParamSpec("emitter_height", .number(0.0...20.0), "Cylinder or Cone emitter height", group: "Emitter", step: 0.05),
            ParamSpec("emitter_sweep", .number(1.0...360.0), "Emitter azimuth sweep angle in degrees", group: "Emitter", step: 5),

            // Life & Motion
            ParamSpec("lifetime_min", .number(0.1...30.0), "Minimum particle lifetime in seconds", group: "Life & Motion", step: 0.1),
            ParamSpec("lifetime_max", .number(0.1...30.0), "Maximum particle lifetime in seconds", group: "Life & Motion", step: 0.1),
            ParamSpec("speed", .number(0.0...30.0), "Base birth speed", group: "Life & Motion", step: 0.05),
            ParamSpec("velocity_x", .number(-20.0...20.0), "Emitter velocity direction X", group: "Life & Motion", step: 0.05),
            ParamSpec("velocity_y", .number(-20.0...20.0), "Emitter velocity direction Y", group: "Life & Motion", step: 0.05),
            ParamSpec("velocity_z", .number(-20.0...20.0), "Emitter velocity direction Z", group: "Life & Motion", step: 0.05),
            ParamSpec("velocity_spread", .number(0.0...20.0), "Random spherical velocity spread at birth", group: "Life & Motion", step: 0.05),
            ParamSpec("size", .number(0.002...0.5), "Base particle point size", group: "Life & Motion", step: 0.002),
            ParamSpec("size_end", .number(0.0...2.0), "End-of-life size multiplier", group: "Life & Motion", step: 0.05),
            ParamSpec("size_variation", .number(0.0...0.95), "Per-particle random size variation", group: "Life & Motion", step: 0.05),
            ParamSpec("spin_speed", .number(-20.0...20.0), "Angular spin speed (rad/s)", group: "Life & Motion", step: 0.1),
            ParamSpec("orientation", .choice(OrientationMode.allCases.map(\.rawValue)),
                      "Particle orientation mode (Velocity, Tumbling, Billboard, Y-Aligned, Fixed)", group: "Life & Motion"),
            ParamSpec("velocity_stretch", .number(0.0...5.0), "Elongation along velocity vector when Velocity-aligned", group: "Life & Motion", step: 0.05),

            // Forces & Curl Noise
            ParamSpec("gravity_y", .number(-30.0...30.0), "World Y gravity acceleration", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("drag", .number(0.0...10.0), "Velocity damping / air resistance", group: "Forces & Curl Noise", step: 0.05),
            ParamSpec("turbulence", .number(0.0...25.0), "Divergence-free 3D analytic Curl Noise turbulence strength", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("turbulence_scale", .number(0.05...10.0), "Curl Noise spatial frequency", group: "Forces & Curl Noise", step: 0.05),
            ParamSpec("turbulence_speed", .number(0.0...10.0), "Curl Noise temporal evolution speed", group: "Forces & Curl Noise", step: 0.05),
            ParamSpec("vortex_strength", .number(-25.0...25.0), "Vortex force field strength around Y axis", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("attractor_strength", .number(-25.0...25.0), "Attractor (+) or Repulsor (-) force toward collider center", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("wind_strength", .number(0.0...10.0), "Directional wind field strength", group: "Forces & Curl Noise", step: 0.05),
            ParamSpec("wind_x", .number(-20.0...20.0), "Wind target velocity X", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("wind_y", .number(-20.0...20.0), "Wind target velocity Y", group: "Forces & Curl Noise", step: 0.1),
            ParamSpec("wind_z", .number(-20.0...20.0), "Wind target velocity Z", group: "Forces & Curl Noise", step: 0.1),

            // Flocking (Boids)
            ParamSpec("flocking", .bool, "Enable GPU spatial-hash Boids flocking (separation, alignment, cohesion)", group: "Flocking (Boids)"),
            ParamSpec("flock_radius", .number(0.05...5.0), "Boids neighbor search radius", group: "Flocking (Boids)", step: 0.05),
            ParamSpec("flock_separation", .number(0.0...10.0), "Boids separation weight", group: "Flocking (Boids)", step: 0.1),
            ParamSpec("flock_alignment", .number(0.0...10.0), "Boids velocity alignment weight", group: "Flocking (Boids)", step: 0.1),
            ParamSpec("flock_cohesion", .number(0.0...10.0), "Boids center cohesion weight", group: "Flocking (Boids)", step: 0.1),

            // Colliders & Depth Collision
            ParamSpec("floor_collider", .bool, "Collide with horizontal ground plane at floor_y", group: "Colliders"),
            ParamSpec("floor_y", .number(-10.0...10.0), "Ground plane Y height", group: "Colliders", step: 0.05),
            ParamSpec("collider_kind", .choice(ColliderKind.allCases.map(\.rawValue)),
                      "Analytic + swept 3D obstacle collider shape (None, Sphere, Box, Capsule)", group: "Colliders"),
            ParamSpec("collider_x", .number(-10.0...10.0), "Collider center X", group: "Colliders", step: 0.05),
            ParamSpec("collider_y", .number(-10.0...10.0), "Collider center Y", group: "Colliders", step: 0.05),
            ParamSpec("collider_z", .number(-10.0...10.0), "Collider center Z", group: "Colliders", step: 0.05),
            ParamSpec("collider_radius", .number(0.05...5.0), "Collider radius / half-extent", group: "Colliders", step: 0.05),
            ParamSpec("show_collider", .bool, "Draw collider wireframe overlay (Colliders.metal)", group: "Colliders"),
            ParamSpec("depth_collision", .bool, "Collide particles against 3D Stage scene depth or wired depth texture", group: "Colliders"),
            ParamSpec("depth_thickness", .number(0.02...2.0), "Scene depth surface collision thickness", group: "Colliders", step: 0.02),
            ParamSpec("restitution", .number(0.0...1.5), "Bounce restitution on collision", group: "Colliders", step: 0.05),
            ParamSpec("friction", .number(0.0...1.0), "Surface friction on collision", group: "Colliders", step: 0.05),
            ParamSpec("collision_radius", .number(0.0...0.5), "Particle sphere collision radius", group: "Colliders", step: 0.005),
            ParamSpec("die_on_collision", .bool, "Kill particles immediately on collider contact", group: "Colliders"),

            // Display & Simulation Control (wire a `Point Material` (`pointmat`) or `Material PBR` (`mat3d`) in Patchbay for styling)
            ParamSpec("debug_mode", .choice(DebugMode.allCases.map(\.rawValue)),
                      "Particle diagnostic visualization mode", group: "Simulation"),
            ParamSpec("visible", .bool, "Show this particle system in 3D Stage / Render 3D", group: "Simulation"),
            ParamSpec("seed", .number(1...99999), "Deterministic PCG random seed", group: "Simulation", step: 1),
            ParamSpec("paused", .bool, "Freeze particle simulation step", group: "Simulation"),
            ParamSpec("reset_sim", .bool, "Respawn and clear all particles", group: "Simulation"),
        ]
        // Keep Particles3DNode pure geometry/simulation; material styling comes from a wired `pointmat` or `mat3d` node.
        let filterKeys: Set<String> = [
            "instances", "instance_step_x", "instance_step_y", "instance_step_z",
            "instance_rot_y", "instance_scale", "topology",
            "base_color", "metallic", "roughness", "emissive", "emissive_strength",
            "ibl_intensity", "visible", "wireframe", "double_sided", "vertex_colors",
            "auto_center",
        ]
        specs += super.paramSpecs.filter { !filterKeys.contains($0.name) }
        return specs
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "render_mode": return .string(renderMode.rawValue)
        case "particle_mesh": return .string(particleMeshPreset.rawValue)
        case "capacity": return .float(Double(capacity))
        case "birth_rate": return .float(birthRate)
        case "burst_count": return .float(Double(burstCount))
        case "emitter_shape": return .string(emitterShape.rawValue)
        case "birth_location": return .string(birthLocation.rawValue)
        case "birth_direction": return .string(birthDirection.rawValue)
        case "emitter_radius": return .float(emitterRadius)
        case "emitter_height": return .float(emitterHeight)
        case "emitter_sweep": return .float(emitterSweepDeg)
        case "lifetime_min": return .float(lifetimeMin)
        case "lifetime_max": return .float(lifetimeMax)
        case "speed": return .float(speed)
        case "velocity_x": return .float(velocityX)
        case "velocity_y": return .float(velocityY)
        case "velocity_z": return .float(velocityZ)
        case "velocity_spread": return .float(velocitySpread)
        case "size": return .float(particleSize)
        case "size_end": return .float(particleSizeEnd)
        case "size_variation": return .float(sizeVariation)
        case "spin_speed": return .float(spinSpeed)
        case "orientation": return .string(orientationMode.rawValue)
        case "velocity_stretch": return .float(velocityStretch)
        case "gravity_y": return .float(gravityY)
        case "drag": return .float(drag)
        case "turbulence": return .float(turbulenceStrength)
        case "turbulence_scale": return .float(turbulenceScale)
        case "turbulence_speed": return .float(turbulenceSpeed)
        case "vortex_strength": return .float(vortexStrength)
        case "attractor_strength": return .float(attractorStrength)
        case "wind_strength": return .float(windStrength)
        case "wind_x": return .float(windX)
        case "wind_y": return .float(windY)
        case "wind_z": return .float(windZ)
        case "flocking": return .bool(flockingEnabled)
        case "flock_radius": return .float(flockRadius)
        case "flock_separation": return .float(flockSeparation)
        case "flock_alignment": return .float(flockAlignment)
        case "flock_cohesion": return .float(flockCohesion)
        case "floor_collider": return .bool(floorColliderEnabled)
        case "floor_y": return .float(floorY)
        case "collider_kind": return .string(colliderKind.rawValue)
        case "collider_x": return .float(colliderX)
        case "collider_y": return .float(colliderY)
        case "collider_z": return .float(colliderZ)
        case "collider_radius": return .float(colliderRadius)
        case "show_collider": return .bool(showCollider)
        case "depth_collision": return .bool(depthCollisionEnabled)
        case "depth_thickness": return .float(depthThickness)
        case "restitution": return .float(restitution)
        case "friction": return .float(friction)
        case "collision_radius": return .float(collisionRadius)
        case "die_on_collision": return .bool(dieOnCollision)
        case "end_color": return .string(endColorHex)
        case "blend_mode": return .string(blendMode.rawValue)
        case "softness": return .float(softness)
        case "sort_particles": return .bool(sortParticles)
        case "debug_mode": return .string(debugMode.rawValue)
        case "seed": return .float(Double(seed))
        case "paused": return .bool(isPaused)
        case "reset_sim": return .bool(false)
        default: return super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("render_mode", .string(let s)):
            if let m = RenderMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                renderMode = m
                markDirty()
            }
        case ("particle_mesh", .string(let s)):
            if let p = ParticleMeshPreset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }),
               p != particleMeshPreset {
                particleMeshPreset = p
                if customParticleGeoRevision == 0 {
                    replaceScene(Self.buildPresetMesh(p))
                }
            }
        case ("capacity", .float(let v)):
            let nextCap = Int(clampingRounded: v, to: 64...65_536, nanValue: 4096)
            if nextCap != capacity {
                allocateSimulationBuffers(capacity: nextCap)
                markDirty()
            }
        case ("birth_rate", .float(let v)) where v.isFinite:
            birthRate = min(max(v, 0), 10_000)
            markDirty()
        case ("burst_count", .float(let v)):
            burstCount = Int(clampingRounded: v, to: 0...10_000, nanValue: 0)
            if burstCount > 0 {
                pendingBurst = min(capacity, pendingBurst + burstCount)
            }
            markDirty()
        case ("emitter_shape", .string(let s)):
            if let sh = EmitterShape.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                emitterShape = sh
                markDirty()
            }
        case ("birth_location", .string(let s)):
            if let loc = BirthLocation.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                birthLocation = loc
                markDirty()
            }
        case ("birth_direction", .string(let s)):
            if let dir = BirthDirection.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                birthDirection = dir
                markDirty()
            }
        case ("emitter_radius", .float(let v)) where v.isFinite:
            emitterRadius = min(max(v, 0.0), 20.0); markDirty()
        case ("emitter_height", .float(let v)) where v.isFinite:
            emitterHeight = min(max(v, 0.0), 20.0); markDirty()
        case ("emitter_sweep", .float(let v)) where v.isFinite:
            emitterSweepDeg = min(max(v, 1.0), 360.0); markDirty()
        case ("lifetime_min", .float(let v)) where v.isFinite:
            lifetimeMin = min(max(v, 0.05), 30.0); markDirty()
        case ("lifetime_max", .float(let v)) where v.isFinite:
            lifetimeMax = min(max(v, 0.05), 30.0); markDirty()
        case ("speed", .float(let v)) where v.isFinite:
            speed = min(max(v, 0.0), 30.0); markDirty()
        case ("velocity_x", .float(let v)) where v.isFinite:
            velocityX = min(max(v, -20.0), 20.0); markDirty()
        case ("velocity_y", .float(let v)) where v.isFinite:
            velocityY = min(max(v, -20.0), 20.0); markDirty()
        case ("velocity_z", .float(let v)) where v.isFinite:
            velocityZ = min(max(v, -20.0), 20.0); markDirty()
        case ("velocity_spread", .float(let v)) where v.isFinite:
            velocitySpread = min(max(v, 0.0), 20.0); markDirty()
        case ("size", .float(let v)) where v.isFinite:
            particleSize = min(max(v, 0.002), 2.0)
            updateCurveBuffers()
            markDirty()
        case ("size_end", .float(let v)) where v.isFinite:
            particleSizeEnd = min(max(v, 0.0), 2.0)
            updateCurveBuffers()
            markDirty()
        case ("size_variation", .float(let v)) where v.isFinite:
            sizeVariation = min(max(v, 0.0), 0.95); markDirty()
        case ("spin_speed", .float(let v)) where v.isFinite:
            spinSpeed = min(max(v, -20.0), 20.0); markDirty()
        case ("orientation", .string(let s)):
            if let o = OrientationMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                orientationMode = o; markDirty()
            }
        case ("velocity_stretch", .float(let v)) where v.isFinite:
            velocityStretch = min(max(v, 0.0), 5.0); markDirty()
        case ("gravity_y", .float(let v)) where v.isFinite:
            gravityY = min(max(v, -30.0), 30.0); markDirty()
        case ("drag", .float(let v)) where v.isFinite:
            drag = min(max(v, 0.0), 10.0); markDirty()
        case ("turbulence", .float(let v)) where v.isFinite:
            turbulenceStrength = min(max(v, 0.0), 25.0); markDirty()
        case ("turbulence_scale", .float(let v)) where v.isFinite:
            turbulenceScale = min(max(v, 0.05), 10.0); markDirty()
        case ("turbulence_speed", .float(let v)) where v.isFinite:
            turbulenceSpeed = min(max(v, 0.0), 10.0); markDirty()
        case ("vortex_strength", .float(let v)) where v.isFinite:
            vortexStrength = min(max(v, -25.0), 25.0); markDirty()
        case ("attractor_strength", .float(let v)) where v.isFinite:
            attractorStrength = min(max(v, -25.0), 25.0); markDirty()
        case ("wind_strength", .float(let v)) where v.isFinite:
            windStrength = min(max(v, 0.0), 10.0); markDirty()
        case ("wind_x", .float(let v)) where v.isFinite:
            windX = min(max(v, -20.0), 20.0); markDirty()
        case ("wind_y", .float(let v)) where v.isFinite:
            windY = min(max(v, -20.0), 20.0); markDirty()
        case ("wind_z", .float(let v)) where v.isFinite:
            windZ = min(max(v, -20.0), 20.0); markDirty()
        case ("flocking", .bool(let b)):
            flockingEnabled = b; markDirty()
        case ("flock_radius", .float(let v)) where v.isFinite:
            flockRadius = min(max(v, 0.05), 5.0); markDirty()
        case ("flock_separation", .float(let v)) where v.isFinite:
            flockSeparation = min(max(v, 0.0), 10.0); markDirty()
        case ("flock_alignment", .float(let v)) where v.isFinite:
            flockAlignment = min(max(v, 0.0), 10.0); markDirty()
        case ("flock_cohesion", .float(let v)) where v.isFinite:
            flockCohesion = min(max(v, 0.0), 10.0); markDirty()
        case ("floor_collider", .bool(let b)):
            floorColliderEnabled = b; markDirty()
        case ("floor_y", .float(let v)) where v.isFinite:
            floorY = min(max(v, -10.0), 10.0); markDirty()
        case ("collider_kind", .string(let s)):
            if let ck = ColliderKind.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                colliderKind = ck; markDirty()
            }
        case ("collider_x", .float(let v)) where v.isFinite:
            colliderX = min(max(v, -10.0), 10.0); markDirty()
        case ("collider_y", .float(let v)) where v.isFinite:
            colliderY = min(max(v, -10.0), 10.0); markDirty()
        case ("collider_z", .float(let v)) where v.isFinite:
            colliderZ = min(max(v, -10.0), 10.0); markDirty()
        case ("collider_radius", .float(let v)) where v.isFinite:
            colliderRadius = min(max(v, 0.05), 5.0); markDirty()
        case ("show_collider", .bool(let b)):
            showCollider = b; markDirty()
        case ("depth_collision", .bool(let b)):
            depthCollisionEnabled = b; markDirty()
        case ("depth_thickness", .float(let v)) where v.isFinite:
            depthThickness = min(max(v, 0.02), 2.0); markDirty()
        case ("restitution", .float(let v)) where v.isFinite:
            restitution = min(max(v, 0.0), 1.5); markDirty()
        case ("friction", .float(let v)) where v.isFinite:
            friction = min(max(v, 0.0), 1.0); markDirty()
        case ("collision_radius", .float(let v)) where v.isFinite:
            collisionRadius = min(max(v, 0.0), 0.5); markDirty()
        case ("die_on_collision", .bool(let b)):
            dieOnCollision = b; markDirty()
        case ("base_color", .string(let s)):
            super.setParam("base_color", .string(s))
            updateCurveBuffers()
        case ("end_color", .string(let s)):
            if RGBColor(hex: s) != nil {
                endColorHex = s
                updateCurveBuffers()
                markDirty()
            }
        case ("blend_mode", .string(let s)):
            if let bm = BlendMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                blendMode = bm; markDirty()
            }
        case ("softness", .float(let v)) where v.isFinite:
            softness = min(max(v, 0.0), 2.0); markDirty()
        case ("sort_particles", .bool(let b)):
            sortParticles = b; markDirty()
        case ("debug_mode", .string(let s)):
            if let dm = DebugMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                debugMode = dm; markDirty()
            }
        case ("seed", .float(let v)):
            seed = UInt32(Int(clampingRounded: v, to: 1...99_999, nanValue: 42))
            markDirty()
        case ("paused", .bool(let b)):
            isPaused = b; markDirty()
        case ("reset_sim", .bool(let b)):
            if b { triggerReset() }
        default:
            super.setParam(name, value)
        }
    }

    // MARK: - Ported Metal Shader Source (Simulation.metal, Colliders.metal, Flocking.metal, ParticleSort.metal, Rendering.metal)

    private static func makeShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
        try device.makeLibrary(source: metalShaderSource, options: nil)
    }

    private static let metalShaderSource: String = """
    //
    //  Ported from MetalSprocketsParticles (Simulation.metal, Colliders.metal, Flocking.metal,
    //  ParticleSort.metal, Rendering.metal) + Satin InstanceMatrixUniforms compute output.
    //
    //  MIT License
    //  Copyright (c) 2026 Jonathan Wight
    //
    //  Permission is hereby granted, free of charge, to any person obtaining a copy
    //  of this software and associated documentation files (the "Software"), to deal
    //  in the Software without restriction, including without limitation the rights
    //  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    //  copies of the Software, and to permit persons to whom the Software is
    //  furnished to do so, subject to the following conditions:
    //
    //  The above copyright notice and this permission notice shall be included in all
    //  copies or substantial portions of the Software.
    //
    //  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    //  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    //  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    //  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    //  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    //  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    //  SOFTWARE.
    //

    #include <metal_stdlib>
    using namespace metal;

    #define PARTICLE_CURVE_SAMPLES 64
    #define PARTICLE_FLOCK_TABLE_SIZE 16384

    enum ParticleOrientationMode : uint {
        ParticleOrientationModeBillboard = 0,
        ParticleOrientationModeYAligned = 1,
        ParticleOrientationModeVelocityAligned = 2,
        ParticleOrientationModeFixed = 3,
        ParticleOrientationModeTumbling = 4,
    };

    enum ParticleEmitterShapeKind : uint {
        ParticleEmitterShapeKindPoint = 0,
        ParticleEmitterShapeKindSphere = 1,
        ParticleEmitterShapeKindBox = 2,
        ParticleEmitterShapeKindPlane = 3,
        ParticleEmitterShapeKindDisc = 4,
        ParticleEmitterShapeKindCylinder = 5,
        ParticleEmitterShapeKindCone = 6,
        ParticleEmitterShapeKindTorus = 7,
        ParticleEmitterShapeKindMesh = 8,
    };

    enum ParticleBirthLocation : uint {
        ParticleBirthLocationVolume = 0,
        ParticleBirthLocationSurface = 1,
        ParticleBirthLocationVertices = 2,
    };

    enum ParticleBirthDirection : uint {
        ParticleBirthDirectionVelocity = 0,
        ParticleBirthDirectionNormal = 1,
        ParticleBirthDirectionTangent = 2,
    };

    enum ParticleColliderKind : uint {
        ParticleColliderKindPlane = 1,
        ParticleColliderKindSphere = 2,
        ParticleColliderKindBox = 3,
        ParticleColliderKindCapsule = 4,
    };

    enum ParticleForceFieldKind : uint {
        ParticleForceFieldKindWind = 1,
        ParticleForceFieldKindAttractor = 2,
        ParticleForceFieldKindVortex = 3,
        ParticleForceFieldKindTurbulence = 4,
    };

    enum ParticleBlendMode : uint {
        ParticleBlendModeAlpha = 0,
        ParticleBlendModeAdditive = 1,
        ParticleBlendModeScreen = 2,
        ParticleBlendModeOpaque = 3,
    };

    enum ParticleDebugMode : uint {
        ParticleDebugModeNone = 0,
        ParticleDebugModeWireframe = 1,
        ParticleDebugModeEmitter = 2,
        ParticleDebugModeAge = 3,
        ParticleDebugModeSpeed = 4,
        ParticleDebugModeLifeRemaining = 5,
        ParticleDebugModeSlot = 6,
        ParticleDebugModeOverdraw = 7,
    };

    struct Particle {
        float4 position;   // xyz, w = age
        float4 velocity;   // xyz, w = lifetime (0 = never spawned). Dead when age >= lifetime.
        float4 color;      // Per-particle hue, saturation, brightness, alpha offsets.
        float4 rotation;   // x = angle (rad), y = angular velocity (rad/s), z = initialFrame, w = frameRate
        float4 properties; // x = size scale, y = restitution offset, z = friction offset, w = tint (RGBA8)
    };

    // Satin's exact InstanceMatrixUniforms layout (InstanceMatrixUniforms.metal)
    struct SatinInstanceMatrixUniforms {
        float4x4 modelMatrix;
        float3x3 normalMatrix;
        float4x4 previousModelMatrix;
    };

    struct EmitterMeshTriangle {
        float4 a; // xyz = A, w = cumulative area 0...1
        float4 b;
        float4 c;
    };

    struct ParticleShapeData {
        uint kind;
        uint birthLocation;
        uint birthDirection;
        float sweep;
        float4 centerAndRadius;   // xyz = center, w = radius
        float4 sizeAndHeight;     // xyz = size, w = height
        float4 tubeAndMeshCounts; // x = tubeRadius, y = meshTriangleCount, z = meshVertexCount
    };

    struct ParticleVariationData {
        float4 sizeRestitutionFrictionSpeed;
        float4 color;
        float4 angleAngularFrameRate;
    };

    struct ParticleSpawnData {
        uint seed;
        uint capacity;
        uint sliceStart;
        uint firstSlot;
        uint cursor;
        uint count;
        uint serial;
        uint kill;
    };

    struct SimulationUniforms {
        float4x4 emitterTransform;
        float4x4 simulationToWorld;
        float4x4 worldToSimulation;
        float4 previousOriginAndSpinAngle;
        float4 inheritedVelAndDrag;
        float4 spinAxisAndTime;
        float4 velocityAndSpread;
        float4 gravityAndDelta;
        float4 lifeAndBounce;
        float4 rotationAndStretch;
        uint4 countsAndFlags;
        uint4 extraFlags;
        float4 flockSpeedAndPad;
        ParticleShapeData shape;
        ParticleVariationData variation;
        ParticleSpawnData spawn;
    };

    struct ColliderData {
        uint4 kindAndFlags;
        float4 normalAndDistance;
        float4 centerAndRadius;
        float4 endAndPad;
        float4 halfExtentsAndPad;
        float4 rotation;
        float4 velocityAndPad;
        float4 angularVelAndPad;
        float4 pivotAndPad;
    };

    struct ForceFieldData {
        uint4 kindAndPath;
        float4 params; // x = strength, y = radius, z = scale, w = speed
        float4 velocityAndPad;
        float4 centerAndPad;
        float4 axisAndPad;
    };

    struct FlockData {
        uint sliceStart;
        uint capacity;
        uint windowStart;
        uint windowCount;
        float radius;
        float separationRadius;
        float separation;
        float alignment;
        float cohesion;
        uint maxNeighbors;
        uint pad0;
        uint pad1;
    };

    struct DepthCollisionData {
        float4x4 viewProjection;
        float4x4 inverseViewProjection;
        float4 cameraPosAndThickness;
        uint4 sizeAndFlags; // x = width, y = height, z = enabled, w = reverseZ
    };

    struct ParticleSortKeyParams {
        float4x4 model;
        float4 cameraPositionAndPad;
        float4 cameraForwardAndPad;
        uint4 counts; // x = firstSlot, y = liveCount, z = capacity, w = sliceStart
    };

    struct ParticleRadixParams {
        uint numElements;
        uint numTiles;
        uint elementsPerTile;
        uint shift;
    };

    struct RenderUniforms {
        float4x4 viewProjection;
        float4x4 model;
        float4 cameraRightAndStretch;
        float4 cameraUpAndSoftness;
        float4 cameraPosAndProjY;
        float4 cameraForwardAndSize;
        float4 depthUnprojectAndExposure;
        uint4 modeFlags;
        uint4 debugAndDepthFlags;
        float4 debugRangeAndPad;
    };

    struct WireframeUniforms {
        float4x4 viewProjection;
        float4 color;
    };

    // MARK: - ParticleCommon.h Helpers

    static uint hash(uint v) {
        uint state = v * 747796405u + 2891336453u;
        uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
        return (word >> 22u) ^ word;
    }

    template <typename T>
    static T sampleCurve(constant T *curve, float t) {
        float x = saturate(t) * (PARTICLE_CURVE_SAMPLES - 1);
        uint index = min(uint(x), uint(PARTICLE_CURVE_SAMPLES - 2));
        return mix(curve[index], curve[index + 1], x - float(index));
    }

    static float4 particleTint(Particle p) {
        uint tint = as_type<uint>(p.properties.w);
        return tint == 0 ? float4(1) : unpack_unorm4x8_to_float(tint);
    }

    static float3 rotateAbout(float3 v, float3 axis, float angle) {
        float s = sin(angle);
        float c = cos(angle);
        return v * c + cross(axis, v) * s + axis * dot(axis, v) * (1 - c);
    }

    static float3 tumbleAxis(uint index) {
        float3 axis = float3(hash(index * 3u + 1u), hash(index * 3u + 2u), hash(index * 3u + 3u)) / 4294967295.0 * 2 - 1;
        return length_squared(axis) > 1e-6 ? normalize(axis) : float3(0, 1, 0);
    }

    // MARK: - Simulation.metal (Curl Noise, Force Fields, Shapes, Depth & Analytic Colliders)

    static float3 latticeGradient(int3 corner) {
        uint h = hash(uint(corner.x) * 73856093u ^ uint(corner.y) * 19349663u ^ uint(corner.z) * 83492791u);
        float3 gradient = float3((h & 1) ? 1 : -1, (h & 2) ? 1 : -1, (h & 4) ? 1 : -1);
        gradient[(h >> 3) % 3] = 0;
        return gradient;
    }

    // Gradient noise (quintic) and its analytic derivatives: x = value, yzw = d/dx, d/dy, d/dz.
    // After Inigo Quilez, "Gradient Noise Derivatives".
    static float4 gradientNoiseWithDerivatives(float3 p) {
        int3 cell = int3(floor(p));
        float3 f = p - floor(p);
        float3 u = f * f * f * (f * (f * 6 - 15) + 10);
        float3 du = 30 * f * f * (f * (f - 2) + 1);

        float3 ga = latticeGradient(cell + int3(0, 0, 0));
        float3 gb = latticeGradient(cell + int3(1, 0, 0));
        float3 gc = latticeGradient(cell + int3(0, 1, 0));
        float3 gd = latticeGradient(cell + int3(1, 1, 0));
        float3 ge = latticeGradient(cell + int3(0, 0, 1));
        float3 gf = latticeGradient(cell + int3(1, 0, 1));
        float3 gg = latticeGradient(cell + int3(0, 1, 1));
        float3 gh = latticeGradient(cell + int3(1, 1, 1));

        float va = dot(ga, f - float3(0, 0, 0));
        float vb = dot(gb, f - float3(1, 0, 0));
        float vc = dot(gc, f - float3(0, 1, 0));
        float vd = dot(gd, f - float3(1, 1, 0));
        float ve = dot(ge, f - float3(0, 0, 1));
        float vf = dot(gf, f - float3(1, 0, 1));
        float vg = dot(gg, f - float3(0, 1, 1));
        float vh = dot(gh, f - float3(1, 1, 1));

        float k0 = va;
        float k1 = vb - va;
        float k2 = vc - va;
        float k3 = ve - va;
        float k4 = va - vb - vc + vd;
        float k5 = va - vc - ve + vg;
        float k6 = va - vb - ve + vf;
        float k7 = -va + vb + vc - vd + ve - vf - vg + vh;

        float3 g0 = ga;
        float3 g1 = gb - ga;
        float3 g2 = gc - ga;
        float3 g3 = ge - ga;
        float3 g4 = ga - gb - gc + gd;
        float3 g5 = ga - gc - ge + gg;
        float3 g6 = ga - gb - ge + gf;
        float3 g7 = -ga + gb + gc - gd + ge - gf - gg + gh;

        float value = k0 + k1 * u.x + k2 * u.y + k3 * u.z + k4 * u.x * u.y + k5 * u.y * u.z + k6 * u.z * u.x + k7 * u.x * u.y * u.z;
        float3 derivatives = g0 + g1 * u.x + g2 * u.y + g3 * u.z + g4 * u.x * u.y + g5 * u.y * u.z + g6 * u.z * u.x + g7 * u.x * u.y * u.z
            + du * float3(
                k1 + k4 * u.y + k6 * u.z + k7 * u.y * u.z,
                k2 + k5 * u.z + k4 * u.x + k7 * u.z * u.x,
                k3 + k6 * u.x + k5 * u.y + k7 * u.x * u.y);
        return float4(value, derivatives);
    }

    // Curl of a noise vector potential: divergence-free flow using three analytic derivative evaluations.
    static float3 curlNoise(float3 p) {
        const float3 offsetY = float3(31.4, 17.2, 5.9);
        const float3 offsetZ = float3(-11.7, 43.1, 23.3);
        float3 dx = gradientNoiseWithDerivatives(p).yzw;
        float3 dy = gradientNoiseWithDerivatives(p + offsetY).yzw;
        float3 dz = gradientNoiseWithDerivatives(p + offsetZ).yzw;
        return float3(dz.y - dy.z, dx.z - dz.x, dy.x - dx.y);
    }

    static float fieldFalloff(float distance, float radius) {
        return radius > 0 ? 1 - smoothstep(radius * 0.5, radius, distance) : 1;
    }

    static float3 fieldAcceleration(ForceFieldData field, float3 position, float3 velocity, float time) {
        uint kind = field.kindAndPath.x;
        float strength = field.params.x;
        float radius = field.params.y;
        float scale = field.params.z;
        float speed = field.params.w;

        switch (kind) {
        case ParticleForceFieldKindWind:
            return (field.velocityAndPad.xyz - velocity) * strength;
        case ParticleForceFieldKindAttractor: {
            float3 offset = field.centerAndPad.xyz - position;
            float distance = length(offset);
            return distance > 1e-4 ? offset / distance * strength * fieldFalloff(distance, radius) : float3(0);
        }
        case ParticleForceFieldKindVortex: {
            float3 axis = normalize(field.axisAndPad.xyz);
            float3 offset = position - field.centerAndPad.xyz;
            float3 radial = offset - axis * dot(offset, axis);
            float distance = length(radial);
            return distance > 1e-4 ? cross(axis, radial / distance) * strength * fieldFalloff(distance, radius) : float3(0);
        }
        case ParticleForceFieldKindTurbulence: {
            float3 sample = position * scale + float3(0, 0, time * speed);
            return curlNoise(sample) * strength;
        }
        default:
            return float3(0);
        }
    }

    struct Random {
        uint state;
        float next() { state = hash(state); return float(state) / 4294967295.0; }
        float2 next2() {
            float x = next();
            float y = next();
            return float2(x, y);
        }
        float3 next3() {
            float x = next();
            float y = next();
            float z = next();
            return float3(x, y, z);
        }
        float4 next4() {
            float x = next();
            float y = next();
            float z = next();
            float w = next();
            return float4(x, y, z, w);
        }
        float3 inUnitSphere() {
            for (int i = 0; i < 8; i++) {
                float3 p = next3() * 2.0 - 1.0;
                if (length_squared(p) <= 1.0) { return p; }
            }
            return float3(0);
        }
    };

    struct ShapeSample {
        float3 position;
        float3 normal;
    };

    static float3 sweptDirection(thread Random &rng, float sweep) {
        float azimuth = rng.next() * sweep;
        float y = rng.next() * 2 - 1;
        float r = sqrt(max(0.0, 1 - y * y));
        return float3(r * cos(azimuth), y, r * sin(azimuth));
    }

    static ShapeSample sampleShape(
        thread Random &rng,
        ParticleShapeData shape,
        constant EmitterMeshTriangle *triangles,
        constant float4 *vertices
    ) {
        float sweep = shape.sweep;
        bool surface = shape.birthLocation != ParticleBirthLocationVolume;
        const float twoPi = 6.2831853;
        float radius = shape.centerAndRadius.w;
        float3 size = shape.sizeAndHeight.xyz;
        float height = shape.sizeAndHeight.w;
        float tube = shape.tubeAndMeshCounts.x;
        uint triCount = uint(shape.tubeAndMeshCounts.y);
        uint vertCount = uint(shape.tubeAndMeshCounts.z);

        switch (shape.kind) {
        case ParticleEmitterShapeKindSphere: {
            if (!surface && sweep >= twoPi) {
                float3 offset = rng.inUnitSphere();
                float len = metal::length(offset);
                return { offset * radius, len > 1e-6 ? offset / len : sweptDirection(rng, twoPi) };
            }
            float3 direction = sweptDirection(rng, sweep);
            float distance = surface ? radius : radius * pow(rng.next(), 1.0 / 3.0);
            return { direction * distance, direction };
        }
        case ParticleEmitterShapeKindBox: {
            float3 halfSize = size * 0.5;
            float3 point = (rng.next3() * 2 - 1) * halfSize;
            if (!surface) {
                return { point, sweptDirection(rng, twoPi) };
            }
            float3 areas = float3(halfSize.y * halfSize.z, halfSize.x * halfSize.z, halfSize.x * halfSize.y);
            float pick = rng.next() * max(areas.x + areas.y + areas.z, 1e-6);
            int axis = pick < areas.x ? 0 : (pick < areas.x + areas.y ? 1 : 2);
            float side = rng.next() < 0.5 ? -1 : 1;
            float3 normal = 0;
            normal[axis] = side;
            point[axis] = halfSize[axis] * side;
            return { point, normal };
        }
        case ParticleEmitterShapeKindPlane: {
            float2 halfSize = size.xz * 0.5;
            float2 point = (rng.next2() * 2 - 1) * halfSize;
            return { float3(point.x, 0, point.y), float3(0, 1, 0) };
        }
        case ParticleEmitterShapeKindDisc: {
            float angle = rng.next() * sweep;
            float distance = surface ? radius : radius * sqrt(rng.next());
            return { float3(cos(angle), 0, sin(angle)) * distance, float3(0, 1, 0) };
        }
        case ParticleEmitterShapeKindCylinder: {
            float angle = rng.next() * sweep;
            float3 radial = float3(cos(angle), 0, sin(angle));
            float distance = surface ? radius : radius * sqrt(rng.next());
            float y = (rng.next() - 0.5) * height;
            return { radial * distance + float3(0, y, 0), radial };
        }
        case ParticleEmitterShapeKindCone: {
            float angle = rng.next() * sweep;
            float3 radial = float3(cos(angle), 0, sin(angle));
            float fraction = surface ? 1 - sqrt(rng.next()) : 1 - pow(rng.next(), 1.0 / 3.0);
            float sliceRadius = radius * (1 - fraction);
            float distance = surface ? sliceRadius : sliceRadius * sqrt(rng.next());
            float3 normal = normalize(radial * max(height, 1e-4) + float3(0, radius, 0));
            return { radial * distance + float3(0, fraction * height, 0), normal };
        }
        case ParticleEmitterShapeKindTorus: {
            float angle = rng.next() * sweep;
            float tubeAngle = 0;
            for (int i = 0; i < 8; i++) {
                tubeAngle = rng.next() * twoPi;
                if (rng.next() * (radius + tube) <= radius + tube * cos(tubeAngle)) {
                    break;
                }
            }
            float3 radial = float3(cos(angle), 0, sin(angle));
            float3 normal = radial * cos(tubeAngle) + float3(0, sin(tubeAngle), 0);
            float distance = surface ? tube : tube * sqrt(rng.next());
            return { radial * radius + normal * distance, normal };
        }
        case ParticleEmitterShapeKindMesh: {
            if (shape.birthLocation == ParticleBirthLocationVertices && vertCount > 0) {
                uint index = min(uint(rng.next() * vertCount), vertCount - 1);
                return { vertices[index].xyz, sweptDirection(rng, twoPi) };
            }
            if (triCount == 0) {
                return { float3(0), sweptDirection(rng, twoPi) };
            }
            float target = rng.next();
            uint low = 0;
            uint high = triCount - 1;
            while (low < high) {
                uint middle = (low + high) / 2;
                if (triangles[middle].a.w < target) {
                    low = middle + 1;
                } else {
                    high = middle;
                }
            }
            EmitterMeshTriangle triangle = triangles[low];
            float u = sqrt(rng.next());
            float v = rng.next();
            float3 a = triangle.a.xyz;
            float3 b = triangle.b.xyz;
            float3 c = triangle.c.xyz;
            float3 point = a * (1 - u) + b * (u * (1 - v)) + c * (u * v);
            float3 normal = cross(b - a, c - a);
            float len = metal::length(normal);
            return { point, len > 0 ? normal / len : sweptDirection(rng, twoPi) };
        }
        default:
            return { float3(0), sweptDirection(rng, twoPi) };
        }
    }

    static float3 depthWorldPosition(DepthCollisionData d, texture2d<float, access::read> depth, uint2 pixel) {
        float value = depth.read(pixel).r;
        float2 size = float2(d.sizeAndFlags.xy);
        float2 ndc = (float2(pixel) + 0.5) / size * float2(2, -2) + float2(-1, 1);
        float4 world = d.inverseViewProjection * float4(ndc, value, 1);
        return world.xyz / max(abs(world.w), 1e-6);
    }

    static bool sceneDepthContact(DepthCollisionData d, texture2d<float, access::read> depth, float3 position, thread float3 &surface, thread float3 &normal) {
        float4 clip = d.viewProjection * float4(position, 1);
        if (clip.w <= 1e-5) {
            return false;
        }
        float3 ndc = clip.xyz / clip.w;
        if (any(abs(ndc.xy) >= 1)) {
            return false;
        }
        uint2 dSize = d.sizeAndFlags.xy;
        if (dSize.x < 2 || dSize.y < 2) {
            return false;
        }
        uint2 pixel = min(uint2((ndc.xy * float2(0.5, -0.5) + 0.5) * float2(dSize)), dSize - 1);
        float sceneValue = depth.read(pixel).r;
        bool revZ = d.sizeAndFlags.w != 0;
        bool empty = revZ ? sceneValue <= 1e-6 : sceneValue >= (1.0 - 1e-6);
        bool inFront = revZ ? ndc.z >= sceneValue : ndc.z <= sceneValue;
        if (empty || inFront) {
            return false;
        }
        surface = depthWorldPosition(d, depth, pixel);
        float thickness = d.cameraPosAndThickness.w;
        if (distance(position, surface) > thickness) {
            return false;
        }
        uint2 right = uint2(min(pixel.x + 1, dSize.x - 1), pixel.y);
        uint2 left = uint2(pixel.x > 0 ? pixel.x - 1 : 0, pixel.y);
        uint2 down = uint2(pixel.x, min(pixel.y + 1, dSize.y - 1));
        uint2 up = uint2(pixel.x, pixel.y > 0 ? pixel.y - 1 : 0);
        float3 r = depthWorldPosition(d, depth, right) - surface;
        float3 l = surface - depthWorldPosition(d, depth, left);
        float3 dn = depthWorldPosition(d, depth, down) - surface;
        float3 u = surface - depthWorldPosition(d, depth, up);
        float3 dx = length_squared(r) < length_squared(l) ? r : l;
        float3 dy = length_squared(dn) < length_squared(u) ? dn : u;
        float3 toCamera = d.cameraPosAndThickness.xyz - surface;
        float3 n = cross(dx, dy);
        normal = length_squared(n) > 1e-12 ? normalize(n) : normalize(toCamera);
        if (dot(normal, toCamera) < 0) {
            normal = -normal;
        }
        return true;
    }

    static float3 rotateQuat(float4 q, float3 v) {
        float3 t = 2 * cross(q.xyz, v);
        return v + q.w * t + cross(q.xyz, t);
    }

    static void collide(thread float3 &position, thread float3 &velocity, ColliderData c, float3 normal, float penetration, float restitution, float friction, thread bool &hit) {
        hit = true;
        position += normal * penetration;
        float3 colliderVelocity = c.velocityAndPad.xyz + cross(c.angularVelAndPad.xyz, position - c.pivotAndPad.xyz);
        float3 relative = velocity - colliderVelocity;
        float vn = dot(relative, normal);
        if (vn < 0) {
            float3 normalVelocity = normal * vn;
            float3 tangentVelocity = relative - normalVelocity;
            velocity = colliderVelocity + tangentVelocity * (1.0 - friction) - normalVelocity * restitution;
        }
    }

    static bool sweepSphere(float3 start, float3 end, float3 center, float radius, thread float &t, thread float3 &normal) {
        float3 d = end - start;
        float3 m = start - center;
        float a = dot(d, d);
        float b = dot(m, d);
        float c = dot(m, m) - radius * radius;
        if (a < 1e-12 || c <= 0 || b >= 0) {
            return false;
        }
        float discriminant = b * b - a * c;
        if (discriminant < 0) {
            return false;
        }
        t = (-b - sqrt(discriminant)) / a;
        if (t < 0 || t > 1) {
            return false;
        }
        normal = normalize(m + d * t);
        return true;
    }

    static bool sweepBox(float3 start, float3 end, ColliderData c, float3 halfExtents, thread float &t, thread float3 &normal) {
        float4 inverse = float4(-c.rotation.xyz, c.rotation.w);
        float3 center = c.centerAndRadius.xyz;
        float3 s = rotateQuat(inverse, start - center);
        float3 d = rotateQuat(inverse, end - center) - s;
        float enter = 0;
        float exit = 1;
        int axis = -1;
        for (int i = 0; i < 3; i++) {
            if (abs(d[i]) < 1e-9) {
                if (abs(s[i]) > halfExtents[i]) {
                    return false;
                }
                continue;
            }
            float t0 = (-halfExtents[i] - s[i]) / d[i];
            float t1 = (halfExtents[i] - s[i]) / d[i];
            if (t0 > t1) {
                float swap = t0;
                t0 = t1;
                t1 = swap;
            }
            if (t0 > enter) {
                enter = t0;
                axis = i;
            }
            exit = min(exit, t1);
            if (enter > exit) {
                return false;
            }
        }
        if (axis < 0) {
            return false;
        }
        t = enter;
        float3 local = float3(0);
        local[axis] = d[axis] > 0 ? -1 : 1;
        normal = rotateQuat(c.rotation, local);
        return true;
    }

    static bool sweepCapsule(float3 start, float3 end, ColliderData c, float radius, thread float &t, thread float3 &normal) {
        float3 cStart = c.centerAndRadius.xyz;
        float3 cEnd = c.endAndPad.xyz;
        float3 d1 = end - start;
        float3 d2 = cEnd - cStart;
        float3 r = start - cStart;
        float a = dot(d1, d1);
        float e = dot(d2, d2);
        float f = dot(d2, r);
        if (a < 1e-12) {
            return false;
        }
        float s;
        float u;
        float cc = dot(d1, r);
        if (e < 1e-12) {
            s = saturate(-cc / a);
            u = 0;
        } else {
            float b = dot(d1, d2);
            float denominator = a * e - b * b;
            s = denominator > 1e-12 ? saturate((b * f - cc * e) / denominator) : 0;
            u = (b * s + f) / e;
            if (u < 0) {
                u = 0;
                s = saturate(-cc / a);
            } else if (u > 1) {
                u = 1;
                s = saturate((b - cc) / a);
            }
        }
        float3 onPath = start + d1 * s;
        float3 onAxis = cStart + d2 * u;
        float3 offset = onPath - onAxis;
        float distance = length(offset);
        if (distance >= radius) {
            return false;
        }
        float back = (radius - distance) / max(length(d1), 1e-6);
        t = max(0.0, s - back);
        normal = distance > 1e-6 ? offset / distance : -normalize(d1);
        return true;
    }

    static Particle spawnParticle(
        thread Random &rng,
        constant SimulationUniforms &uniforms,
        constant EmitterMeshTriangle *triangles,
        constant float4 *vertices,
        thread float &birthAge
    ) {
        Particle p;
        ParticleShapeData shape = uniforms.shape;
        ShapeSample sample = sampleShape(rng, shape, triangles, vertices);
        float3 shapeCenter = shape.centerAndRadius.xyz;
        float3 position = shapeCenter + sample.position;

        float3 uVel = uniforms.velocityAndSpread.xyz;
        float uSpread = uniforms.velocityAndSpread.w;
        float baseSpeed = length(uVel);
        float3 baseVelocity = uVel;
        if (shape.birthDirection == ParticleBirthDirectionNormal) {
            baseVelocity = sample.normal * baseSpeed;
        } else if (shape.birthDirection == ParticleBirthDirectionTangent) {
            float3 around = cross(float3(0, 1, 0), position - shapeCenter);
            float aroundLength = length(around);
            baseVelocity = (aroundLength > 1e-6 ? around / aroundLength : sample.normal) * baseSpeed;
        }
        float3 velocity = baseVelocity + rng.inUnitSphere() * uSpread;
        float lifetime = mix(uniforms.lifeAndBounce.x, uniforms.lifeAndBounce.y, rng.next());
        birthAge = rng.next();

        ParticleVariationData variation = uniforms.variation;
        float angle = uniforms.rotationAndStretch.x + (rng.next() * 2 - 1) * variation.angleAngularFrameRate.x;
        float angularVelocity = uniforms.rotationAndStretch.y + (rng.next() * 2 - 1) * variation.angleAngularFrameRate.y;
        float sizeScale = max(0.05, 1 + (rng.next() * 2 - 1) * variation.sizeRestitutionFrictionSpeed.x);
        float restitutionOffset = (rng.next() * 2 - 1) * variation.sizeRestitutionFrictionSpeed.y;
        float frictionOffset = (rng.next() * 2 - 1) * variation.sizeRestitutionFrictionSpeed.z;
        float speedOffset = (rng.next() * 2 - 1) * variation.sizeRestitutionFrictionSpeed.w;
        float spd = length(velocity);
        if (spd > 1e-6) {
            velocity *= max(0.0, spd + speedOffset) / spd;
        }
        float4 colorOffset = (rng.next4() * 2 - 1) * variation.color;

        position = (uniforms.emitterTransform * float4(position, 1)).xyz;
        position += (uniforms.previousOriginAndSpinAngle.xyz - uniforms.emitterTransform[3].xyz) * birthAge;
        velocity = (uniforms.emitterTransform * float4(velocity, 0)).xyz + uniforms.inheritedVelAndDrag.xyz;

        p.position = float4(position, 0);
        p.velocity = float4(velocity, lifetime);
        p.rotation = float4(angle, angularVelocity, 0, 0);
        p.color = colorOffset;
        p.properties = float4(sizeScale, restitutionOffset, frictionOffset, as_type<float>(0u));
        return p;
    }

    static void writeSatinInstance(
        device SatinInstanceMatrixUniforms *satinInstances,
        uint id,
        Particle p,
        bool born,
        constant SimulationUniforms &uniforms,
        constant float *sizeCurve
    ) {
        float lifetime = p.velocity.w;
        float age = p.position.w;
        if (lifetime <= 0 || age >= lifetime) {
            satinInstances[id].modelMatrix = float4x4(0.0);
            satinInstances[id].normalMatrix = float3x3(0.0);
            satinInstances[id].previousModelMatrix = float4x4(0.0);
            return;
        }
        float4x4 prevModel = satinInstances[id].modelMatrix;
        float t = saturate(age / max(lifetime, 1e-4));
        float sz = max(sampleCurve(sizeCurve, t) * p.properties.x, 1e-4);
        uint orientMode = uniforms.countsAndFlags.w;
        float stretch = 1.0;

        float3 r0 = float3(1, 0, 0);
        float3 r1 = float3(0, 1, 0);
        float3 r2 = float3(0, 0, 1);

        if (orientMode == ParticleOrientationModeVelocityAligned) {
            float spd = length(p.velocity.xyz);
            if (spd > 1e-4) {
                r1 = p.velocity.xyz / spd;
                float3 helper = abs(r1.y) < 0.9 ? float3(0, 1, 0) : float3(1, 0, 0);
                r0 = normalize(cross(helper, r1));
                r2 = cross(r0, r1);
                stretch = 1.0 + uniforms.rotationAndStretch.z * spd;
            }
        } else {
            float3 axis = tumbleAxis(id);
            r0 = rotateAbout(float3(1, 0, 0), axis, p.rotation.x);
            r1 = rotateAbout(float3(0, 1, 0), axis, p.rotation.x);
            r2 = rotateAbout(float3(0, 0, 1), axis, p.rotation.x);
        }

        float4x4 modelMat = float4x4(
            float4(r0 * sz, 0.0),
            float4(r1 * (sz * stretch), 0.0),
            float4(r2 * sz, 0.0),
            float4(p.position.xyz, 1.0)
        );
        satinInstances[id].modelMatrix = modelMat;
        satinInstances[id].normalMatrix = float3x3(r0, r1, r2);
        satinInstances[id].previousModelMatrix = (born || prevModel[3].w == 0.0) ? modelMat : prevModel;
    }

    kernel void resetParticles(
        device Particle *particles [[buffer(0)]],
        device SatinInstanceMatrixUniforms *satinInstances [[buffer(1)]],
        constant uint &capacity [[buffer(2)]],
        uint id [[thread_position_in_grid]]
    ) {
        if (id >= capacity) { return; }
        Particle dead = {};
        particles[id] = dead;
        satinInstances[id].modelMatrix = float4x4(0.0);
        satinInstances[id].normalMatrix = float3x3(0.0);
        satinInstances[id].previousModelMatrix = float4x4(0.0);
    }

    kernel void updateParticles(
        device Particle *particles [[buffer(0)]],
        constant SimulationUniforms &uniforms [[buffer(1)]],
        constant ColliderData *colliders [[buffer(2)]],
        constant ForceFieldData *forceFields [[buffer(3)]],
        constant EmitterMeshTriangle *meshTriangles [[buffer(4)]],
        constant float4 *meshVertices [[buffer(5)]],
        constant DepthCollisionData &depthCollision [[buffer(6)]],
        const device float4 *steering [[buffer(7)]],
        device SatinInstanceMatrixUniforms *satinInstances [[buffer(8)]],
        constant float *sizeCurve [[buffer(9)]],
        texture2d<float, access::read> sceneDepth [[texture(0)]],
        uint localID [[thread_position_in_grid]]
    ) {
        ParticleSpawnData spawn = uniforms.spawn;
        uint capacity = spawn.capacity;
        if (localID >= capacity) {
            return;
        }
        uint slot = (spawn.firstSlot + localID) % capacity;
        uint id = spawn.sliceStart + slot;
        Particle p = particles[id];
        float dt = uniforms.gravityAndDelta.w;

        if (spawn.kill != 0) {
            p.position.w = 0;
            p.velocity.w = 0;
        }

        uint offset = (slot + capacity - spawn.cursor) % capacity;
        bool born = offset < spawn.count;
        if (born) {
            Random rng { hash(hash(spawn.serial + offset) ^ spawn.seed) };
            float birthAge;
            p = spawnParticle(rng, uniforms, meshTriangles, meshVertices, birthAge);
            dt *= birthAge;
        }

        float lifetime = p.velocity.w;
        float age = p.position.w;
        if (lifetime <= 0 || age >= lifetime) {
            particles[id] = p;
            writeSatinInstance(satinInstances, id, p, born, uniforms, sizeCurve);
            return;
        }
        age += dt;

        float3 position = p.position.xyz;
        float3 velocity = p.velocity.xyz;
        float3 startPosition = position;

        // Gravity & Force Fields (Wind, Attractor, Vortex, Analytic Curl Noise Turbulence)
        velocity += uniforms.gravityAndDelta.xyz * dt;
        float3 acceleration = 0;
        uint forceFieldCount = uniforms.countsAndFlags.y;
        float time = uniforms.spinAxisAndTime.w;
        for (uint i = 0; i < forceFieldCount; i++) {
            acceleration += fieldAcceleration(forceFields[i], position, velocity, time);
        }
        velocity += acceleration * dt;

        // Boids Flocking steering
        if (uniforms.extraFlags.y != 0) {
            velocity += steering[id].xyz * dt;
            float spd = length(velocity);
            float2 range = uniforms.flockSpeedAndPad.xy;
            if (spd > 1e-5) {
                velocity *= clamp(spd, range.x, range.y) / spd;
            }
        }

        float drag = uniforms.inheritedVelAndDrag.w;
        velocity *= max(0.0, 1.0 - drag * dt);
        position += velocity * dt;
        p.rotation.x += p.rotation.y * dt;

        float restitution = max(0.0, uniforms.lifeAndBounce.z + p.properties.y);
        float friction = saturate(uniforms.lifeAndBounce.w + p.properties.z);
        float collisionRadius = uniforms.rotationAndStretch.w;

        bool hit = false;
        uint colliderCount = uniforms.countsAndFlags.x;
        for (uint i = 0; i < colliderCount; i++) {
            bool hitBefore = hit;
            hit = false;
            ColliderData c = colliders[i];
            uint kind = c.kindAndFlags.x;
            float cDist = c.normalAndDistance.w + collisionRadius;
            float cRad = c.centerAndRadius.w + collisionRadius;
            float3 cHalf = c.halfExtentsAndPad.xyz + collisionRadius;
            float3 cCenter = c.centerAndRadius.xyz;

            if (kind == ParticleColliderKindPlane) {
                float3 n = c.normalAndDistance.xyz;
                float distance = dot(position, n) - cDist;
                if (distance < 0) {
                    collide(position, velocity, c, n, -distance, restitution, friction, hit);
                }
            } else if (kind == ParticleColliderKindSphere) {
                float3 off = position - cCenter;
                float distance = length(off);
                if (distance < cRad && distance > 0) {
                    collide(position, velocity, c, off / distance, cRad - distance, restitution, friction, hit);
                }
            } else if (kind == ParticleColliderKindBox) {
                float4 inverse = float4(-c.rotation.xyz, c.rotation.w);
                float3 local = rotateQuat(inverse, position - cCenter);
                float3 depth = cHalf - abs(local);
                if (all(depth > 0)) {
                    float3 normal = float3(0);
                    float penetration;
                    if (depth.x < depth.y && depth.x < depth.z) { normal.x = sign(local.x) != 0 ? sign(local.x) : 1; penetration = depth.x; }
                    else if (depth.y < depth.z) { normal.y = sign(local.y) != 0 ? sign(local.y) : 1; penetration = depth.y; }
                    else { normal.z = sign(local.z) != 0 ? sign(local.z) : 1; penetration = depth.z; }
                    collide(position, velocity, c, rotateQuat(c.rotation, normal), penetration, restitution, friction, hit);
                }
            } else if (kind == ParticleColliderKindCapsule) {
                float3 start = cCenter;
                float3 axis = c.endAndPad.xyz - start;
                float lenSq = length_squared(axis);
                float t = lenSq > 0 ? saturate(dot(position - start, axis) / lenSq) : 0;
                float3 off = position - (start + axis * t);
                float distance = length(off);
                if (distance < cRad && distance > 0) {
                    collide(position, velocity, c, off / distance, cRad - distance, restitution, friction, hit);
                }
            }

            if (!hit && kind != ParticleColliderKindPlane) {
                float3 start = startPosition + c.velocityAndPad.xyz * dt;
                float t;
                float3 normal;
                bool crossed = (kind == ParticleColliderKindSphere) ? sweepSphere(start, position, cCenter, cRad, t, normal)
                    : (kind == ParticleColliderKindBox) ? sweepBox(start, position, c, cHalf, t, normal)
                    : sweepCapsule(start, position, c, cRad, t, normal);
                if (crossed) {
                    position = start + (position - start) * t + normal * 1e-4;
                    collide(position, velocity, c, normal, 0, restitution, friction, hit);
                }
            }
            hit = hit || hitBefore;
        }

        // Scene Depth Collision (Simulation.metal sceneDepthContact)
        if (uniforms.extraFlags.x != 0 && depthCollision.sizeAndFlags.z != 0) {
            float3 surface;
            float3 normal;
            if (sceneDepthContact(depthCollision, sceneDepth, position, surface, normal)) {
                bool depthHit = false;
                ColliderData still = {};
                position = surface + normal * (1e-3 + collisionRadius);
                collide(position, velocity, still, normal, 0, restitution, friction, depthHit);
                hit = true;
            }
        }

        if (hit) {
            p.rotation.y *= 1.0 - friction;
        }
        if (hit && uniforms.countsAndFlags.z != 0) {
            age = lifetime;
        }

        p.position = float4(position, age);
        p.velocity = float4(velocity, lifetime);
        particles[id] = p;
        writeSatinInstance(satinInstances, id, p, born, uniforms, sizeCurve);
    }

    // MARK: - Flocking.metal (Spatial-Hash Boids)

    namespace Flocking {
        static bool isAlive(Particle p) {
            return p.velocity.w > 0 && p.position.w < p.velocity.w;
        }
        static int3 cellOf(float3 position, float cellSize) {
            return int3(floor(position / max(cellSize, 1e-4)));
        }
        static uint hashCell(int3 cell) {
            uint h = uint(cell.x) * 73856093u ^ uint(cell.y) * 19349663u ^ uint(cell.z) * 83492791u;
            return h % PARTICLE_FLOCK_TABLE_SIZE;
        }
        static uint slotIndex(constant FlockData &flock, uint offset) {
            return flock.sliceStart + (flock.windowStart + offset) % flock.capacity;
        }
    }

    kernel void flockClear(device atomic_uint *cellCounts [[buffer(0)]], uint index [[thread_position_in_grid]]) {
        if (index < PARTICLE_FLOCK_TABLE_SIZE) {
            atomic_store_explicit(&cellCounts[index], 0, memory_order_relaxed);
        }
    }

    kernel void flockCount(
        const device Particle *particles [[buffer(0)]],
        constant FlockData &flock [[buffer(1)]],
        device atomic_uint *cellCounts [[buffer(2)]],
        device uint *particleCells [[buffer(3)]],
        uint offset [[thread_position_in_grid]]
    ) {
        if (offset >= flock.windowCount) { return; }
        Particle p = particles[Flocking::slotIndex(flock, offset)];
        if (!Flocking::isAlive(p)) {
            particleCells[offset] = 0xFFFFFFFFu;
            return;
        }
        uint cell = Flocking::hashCell(Flocking::cellOf(p.position.xyz, flock.radius));
        particleCells[offset] = cell;
        atomic_fetch_add_explicit(&cellCounts[cell], 1, memory_order_relaxed);
    }

    kernel void flockScan(device uint *cellCounts [[buffer(0)]], device uint *cellStarts [[buffer(1)]], uint index [[thread_position_in_grid]]) {
        if (index != 0) { return; }
        uint total = 0;
        for (uint i = 0; i < PARTICLE_FLOCK_TABLE_SIZE; i++) {
            uint count = cellCounts[i];
            cellStarts[i] = total;
            cellCounts[i] = total;
            total += count;
        }
    }

    kernel void flockScatter(
        constant FlockData &flock [[buffer(0)]],
        device atomic_uint *cellCursors [[buffer(1)]],
        const device uint *particleCells [[buffer(2)]],
        device uint *scatteredOffsets [[buffer(3)]],
        uint offset [[thread_position_in_grid]]
    ) {
        if (offset >= flock.windowCount || particleCells[offset] == 0xFFFFFFFFu) { return; }
        uint position = atomic_fetch_add_explicit(&cellCursors[particleCells[offset]], 1, memory_order_relaxed);
        scatteredOffsets[position] = offset;
    }

    kernel void flockSortCells(
        constant FlockData &flock [[buffer(0)]],
        const device uint *cellStarts [[buffer(1)]],
        const device uint *cellEnds [[buffer(2)]],
        const device uint *particleCells [[buffer(3)]],
        const device uint *scatteredOffsets [[buffer(4)]],
        device uint *sortedOffsets [[buffer(5)]],
        uint offset [[thread_position_in_grid]]
    ) {
        if (offset >= flock.windowCount || particleCells[offset] == 0xFFFFFFFFu) { return; }
        uint cell = particleCells[offset];
        uint start = cellStarts[cell];
        uint end = cellEnds[cell];
        uint before = 0;
        for (uint i = start; i < end; i++) {
            before += scatteredOffsets[i] < offset ? 1 : 0;
        }
        sortedOffsets[start + before] = offset;
    }

    kernel void flockSteer(
        const device Particle *particles [[buffer(0)]],
        constant FlockData &flock [[buffer(1)]],
        const device uint *cellStarts [[buffer(2)]],
        const device uint *cellEnds [[buffer(3)]],
        const device uint *sortedOffsets [[buffer(4)]],
        device float4 *steering [[buffer(5)]],
        uint offset [[thread_position_in_grid]]
    ) {
        if (offset >= flock.windowCount) { return; }
        uint id = Flocking::slotIndex(flock, offset);
        Particle p = particles[id];
        if (!Flocking::isAlive(p)) {
            steering[id] = float4(0);
            return;
        }
        float3 position = p.position.xyz;
        float3 velocity = p.velocity.xyz;
        int3 home = Flocking::cellOf(position, flock.radius);
        float3 separation = 0;
        float3 averageVelocity = 0;
        float3 center = 0;
        uint neighbors = 0;
        uint visited[27];
        uint visitedCount = 0;
        float radiusSquared = flock.radius * flock.radius;
        float separationSquared = flock.separationRadius * flock.separationRadius;

        for (int z = -1; z <= 1; z++) {
            for (int y = -1; y <= 1; y++) {
                for (int x = -1; x <= 1; x++) {
                    uint cell = Flocking::hashCell(home + int3(x, y, z));
                    bool seen = false;
                    for (uint i = 0; i < visitedCount; i++) {
                        seen = seen || visited[i] == cell;
                    }
                    if (seen) { continue; }
                    visited[visitedCount++] = cell;
                    for (uint i = cellStarts[cell]; i < cellEnds[cell] && neighbors < flock.maxNeighbors; i++) {
                        uint otherOffset = sortedOffsets[i];
                        if (otherOffset == offset) { continue; }
                        Particle other = particles[Flocking::slotIndex(flock, otherOffset)];
                        float3 away = position - other.position.xyz;
                        float distanceSquared = dot(away, away);
                        if (distanceSquared > radiusSquared) { continue; }
                        if (distanceSquared < separationSquared && distanceSquared > 1e-10) {
                            separation += away / distanceSquared;
                        }
                        averageVelocity += other.velocity.xyz;
                        center += other.position.xyz;
                        neighbors++;
                    }
                }
            }
        }
        float3 steer = separation * flock.separation;
        if (neighbors > 0) {
            float count = float(neighbors);
            steer += (averageVelocity / count - velocity) * flock.alignment;
            steer += (center / count - position) * flock.cohesion;
        }
        steering[id] = float4(steer, 1);
    }

    // MARK: - ParticleSort.metal (16-bit Depth Key LSD Radix Sort)

    inline ushort floatFlip16(ushort f) {
        ushort mask = ushort(short(f) >> 15) | 0x8000u;
        return f ^ mask;
    }

    kernel void buildSortRecords(
        device const Particle *particles [[buffer(0)]],
        device uint2 *records [[buffer(1)]],
        constant ParticleSortKeyParams &p [[buffer(2)]],
        uint i [[thread_position_in_grid]]
    ) {
        uint count = p.counts.y;
        if (i >= count) { return; }
        uint index = p.counts.w + (p.counts.x + i) % p.counts.z;
        Particle particle = particles[index];
        bool alive = particle.velocity.w > 0 && particle.position.w < particle.velocity.w;
        ushort key = 0xFFFFu;
        if (alive) {
            float3 world = (p.model * float4(particle.position.xyz, 1)).xyz;
            float depth = dot(world - p.cameraPositionAndPad.xyz, p.cameraForwardAndPad.xyz);
            key = min(floatFlip16(as_type<ushort>(half(-depth))), ushort(0xFFFEu));
        }
        records[i] = uint2(key, index);
    }

    kernel void radixHistogram(
        device const uint2 *records [[buffer(0)]],
        device uint *hist [[buffer(1)]],
        constant ParticleRadixParams &p [[buffer(2)]],
        uint tile [[threadgroup_position_in_grid]],
        uint lid [[thread_position_in_threadgroup]],
        uint tsize [[threads_per_threadgroup]]
    ) {
        threadgroup atomic_uint tgHist[256];
        for (uint d = lid; d < 256; d += tsize) {
            atomic_store_explicit(&tgHist[d], 0u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint start = tile * p.elementsPerTile;
        uint end = min(start + p.elementsPerTile, p.numElements);
        for (uint i = start + lid; i < end; i += tsize) {
            uint digit = (records[i].x >> p.shift) & 0xFFu;
            atomic_fetch_add_explicit(&tgHist[digit], 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint d = lid; d < 256; d += tsize) {
            hist[d * p.numTiles + tile] = atomic_load_explicit(&tgHist[d], memory_order_relaxed);
        }
    }

    kernel void radixScanOffsets(
        device const uint *hist [[buffer(0)]],
        device uint *offset [[buffer(1)]],
        device uint *total [[buffer(2)]],
        constant ParticleRadixParams &p [[buffer(3)]],
        uint digit [[thread_position_in_grid]]
    ) {
        if (digit >= 256) { return; }
        uint running = 0;
        uint base = digit * p.numTiles;
        for (uint t = 0; t < p.numTiles; t++) {
            offset[base + t] = running;
            running += hist[base + t];
        }
        total[digit] = running;
    }

    kernel void radixScanDigitBase(
        device const uint *total [[buffer(0)]],
        device uint *digitBase [[buffer(1)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid != 0) { return; }
        uint running = 0;
        for (uint d = 0; d < 256; d++) {
            digitBase[d] = running;
            running += total[d];
        }
    }

    kernel void radixScatter(
        device const uint2 *inRecords [[buffer(0)]],
        device uint2 *outRecords [[buffer(1)]],
        device const uint *offset [[buffer(2)]],
        device const uint *digitBase [[buffer(3)]],
        constant ParticleRadixParams &p [[buffer(4)]],
        uint tile [[threadgroup_position_in_grid]],
        uint lane [[thread_position_in_threadgroup]],
        uint tsize [[threads_per_threadgroup]]
    ) {
        threadgroup uint cursor[256];
        for (uint d = lane; d < 256; d += tsize) {
            cursor[d] = digitBase[d] + offset[d * p.numTiles + tile];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint start = tile * p.elementsPerTile;
        uint end = min(start + p.elementsPerTile, p.numElements);
        uint n = end > start ? end - start : 0u;
        for (uint chunk = 0; chunk < p.elementsPerTile; chunk += tsize) {
            uint local = chunk + lane;
            bool active = local < n;
            uint2 record = active ? inRecords[start + local] : uint2(0u, 0u);
            uint digit = active ? ((record.x >> p.shift) & 0xFFu) : 0u;
            uint peers = uint((simd_vote::vote_t)simd_ballot(active));
            for (uint b = 0; b < 8; b++) {
                bool bit = (digit >> b) & 1u;
                uint ball = uint((simd_vote::vote_t)simd_ballot(bit));
                peers &= bit ? ball : ~ball;
            }
            uint rank = popcount(peers & ((1u << lane) - 1u));
            uint total = popcount(peers);
            threadgroup_barrier(mem_flags::mem_threadgroup);
            uint base = active ? cursor[digit] : 0u;
            if (active) {
                outRecords[base + rank] = record;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (active && rank == 0) {
                cursor[digit] += total;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }

    // MARK: - Rendering.metal & Colliders.metal (Sprites & Collider Wireframes)

    static float3 rgbToHSV(float3 c) {
        float4 k = float4(0, -1.0 / 3.0, 2.0 / 3.0, -1);
        float4 p = c.g < c.b ? float4(c.bg, k.wz) : float4(c.gb, k.xy);
        float4 q = c.r < p.x ? float4(p.xyw, c.r) : float4(c.r, p.yzx);
        float d = q.x - min(q.w, q.y);
        return float3(abs(q.z + (q.w - q.y) / (6 * d + 1e-10)), d / (q.x + 1e-10), q.x);
    }

    static float3 hsvToRGB(float3 c) {
        float3 p = abs(fract(c.xxx + float3(1, 2.0 / 3.0, 1.0 / 3.0)) * 6 - 3);
        return c.z * mix(float3(1), saturate(p - 1), c.y);
    }

    static float4 applyColorVariation(float4 color, float4 offset) {
        if (all(offset == 0)) { return color; }
        float3 hsv = rgbToHSV(color.rgb);
        hsv.x = fract(hsv.x + offset.x);
        hsv.y = saturate(hsv.y + offset.y);
        hsv.z = max(0.0, hsv.z + offset.z);
        return float4(hsvToRGB(hsv), saturate(color.a + offset.w));
    }

    static float3 heatColor(float t) {
        t = saturate(t);
        return saturate(float3(1.5 - abs(4 * t - 3), 1.5 - abs(4 * t - 2), 1.5 - abs(4 * t - 1)));
    }

    static float4 debugColor(constant RenderUniforms &uniforms, float4 color, Particle p, uint index, float t) {
        uint debugMode = uniforms.debugAndDepthFlags.x;
        switch (debugMode) {
        case ParticleDebugModeWireframe:
            return float4(0.3, 1.0, 0.4, 1.0);
        case ParticleDebugModeAge:
            return float4(heatColor(t), 1.0);
        case ParticleDebugModeSpeed: {
            float spd = length(p.velocity.xyz);
            float2 range = uniforms.debugRangeAndPad.xy;
            return float4(heatColor((spd - range.x) / max(range.y - range.x, 1e-5)), 1.0);
        }
        case ParticleDebugModeLifeRemaining:
            return float4(heatColor(1.0 - (p.velocity.w - p.position.w) / max(uniforms.debugRangeAndPad.y, 1e-5)), 1.0);
        case ParticleDebugModeSlot:
            return float4(heatColor(float(index) / float(max(uniforms.debugAndDepthFlags.z, 1u))), 1.0);
        case ParticleDebugModeOverdraw:
            return float4(0.08, 0.04, 0.02, 1.0);
        default:
            return color;
        }
    }

    struct VertexOut {
        float4 position [[position]];
        float4 color;
        float2 uv;
        float2 texcoord;
        float viewDepth;
    };

    vertex VertexOut particleVertex(
        uint vertexID [[vertex_id]],
        uint instanceID [[instance_id]],
        const device Particle *particles [[buffer(0)]],
        constant RenderUniforms &uniforms [[buffer(1)]],
        constant float4 *colorCurve [[buffer(2)]],
        constant float *sizeCurve [[buffer(3)]],
        const device uint2 *sortRecords [[buffer(4)]]
    ) {
        const float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        uint index = uniforms.modeFlags.w != 0 ? sortRecords[instanceID].y : instanceID;
        Particle p = particles[index];
        if (p.velocity.w <= 0 || p.position.w >= p.velocity.w) {
            VertexOut dead = {};
            dead.position = float4(0);
            return dead;
        }

        VertexOut out = {};
        float age = p.position.w;
        float lifetime = p.velocity.w;
        float t = saturate(age / lifetime);
        float size = sampleCurve(sizeCurve, t) * p.properties.x * uniforms.cameraForwardAndSize.w;
        float2 corner = corners[vertexID];

        float3 right = uniforms.cameraRightAndStretch.xyz;
        float3 up = uniforms.cameraUpAndSoftness.xyz;
        float stretch = 1.0;
        float3 center = (uniforms.model * float4(p.position.xyz, 1)).xyz;
        float3 toCamera = uniforms.cameraPosAndProjY.xyz - center;
        uint orientMode = uniforms.modeFlags.x;

        switch (orientMode) {
        case ParticleOrientationModeYAligned: {
            float3 side = cross(float3(0, 1, 0), toCamera);
            if (length_squared(side) > 1e-8) {
                right = normalize(side);
                up = float3(0, 1, 0);
            }
            break;
        }
        case ParticleOrientationModeVelocityAligned: {
            float3 vel = (uniforms.model * float4(p.velocity.xyz, 0)).xyz;
            float spd = length(vel);
            float3 side = cross(vel, toCamera);
            if (spd > 1e-4 && length_squared(side) > 1e-8) {
                up = vel / spd;
                right = normalize(side);
                stretch = 1.0 + uniforms.cameraRightAndStretch.w * spd;
            }
            break;
        }
        case ParticleOrientationModeFixed: {
            float3 normal = float3(0, 1, 0);
            right = float3(1, 0, 0);
            up = cross(normal, right);
            break;
        }
        case ParticleOrientationModeTumbling: {
            float3 axis = tumbleAxis(index);
            right = rotateAbout(float3(1, 0, 0), axis, p.rotation.x);
            up = rotateAbout(float3(0, 1, 0), axis, p.rotation.x);
            break;
        }
        default:
            break;
        }

        float spin = orientMode == ParticleOrientationModeTumbling ? 0 : p.rotation.x;
        float s = sin(spin);
        float c = cos(spin);
        float2 stretched = float2(corner.x, corner.y * stretch);
        float2 offset = float2(c * stretched.x - s * stretched.y, s * stretched.x + c * stretched.y);
        float3 world = center + (right * offset.x + up * offset.y) * size;
        out.position = uniforms.viewProjection * float4(world, 1);

        float4 baseCol = applyColorVariation(sampleCurve(colorCurve, t), p.color) * particleTint(p);
        baseCol.rgb *= uniforms.depthUnprojectAndExposure.w;
        out.color = debugColor(uniforms, baseCol, p, index, t);
        out.viewDepth = dot(world - uniforms.cameraPosAndProjY.xyz, uniforms.cameraForwardAndSize.xyz);
        out.uv = corner;
        out.texcoord = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
        return out;
    }

    fragment float4 particleFragment(
        VertexOut in [[stage_in]],
        constant RenderUniforms &uniforms [[buffer(0)]],
        texture2d<float, access::sample> sprite [[texture(0)]],
        texture2d<float, access::read> sceneDepth [[texture(1)]],
        sampler spriteSampler [[sampler(0)]]
    ) {
        float4 color = in.color;
        float softness = uniforms.cameraUpAndSoftness.w;
        if (uniforms.debugAndDepthFlags.y != 0 && softness > 0) {
            uint2 pixel = uint2(in.position.xy);
            if (pixel.x < sceneDepth.get_width() && pixel.y < sceneDepth.get_height()) {
                float depth = sceneDepth.read(pixel).r;
                if (depth > 1e-6) {
                    float3 unproject = uniforms.depthUnprojectAndExposure.xyz;
                    float sceneDistance = unproject.y / max(unproject.x - depth * unproject.z, 1e-5);
                    color.a *= saturate((sceneDistance - in.viewDepth) / softness);
                }
            }
        }

        float4 base;
        float feather = clamp(uniforms.debugRangeAndPad.z, 0.02, 0.95);
        uint shapeMode = uniforms.modeFlags.z;
        if (shapeMode == 1u) {
            base = sprite.sample(spriteSampler, in.texcoord);
        } else if (shapeMode == 2u) {
            // Crisp anti-aliased circular GPU point dot
            float dist = length(in.uv);
            if (dist > 1.0) { discard_fragment(); }
            float coverage = 1.0 - smoothstep(1.0 - feather, 1.0, dist);
            base = float4(coverage, coverage, coverage, coverage);
        } else if (shapeMode == 3u) {
            // Hollow ring point
            float dist = length(in.uv);
            if (dist > 1.0) { discard_fragment(); }
            float outer = 1.0 - smoothstep(1.0 - feather * 0.6, 1.0, dist);
            float inner = smoothstep(0.45 - feather * 0.4, 0.58, dist);
            float coverage = outer * inner;
            if (coverage <= 0.001) { discard_fragment(); }
            base = float4(coverage, coverage, coverage, coverage);
        } else if (shapeMode == 4u) {
            // Crisp square point
            float d = max(abs(in.uv.x), abs(in.uv.y));
            float coverage = 1.0 - smoothstep(1.0 - feather, 1.0, d);
            base = float4(coverage, coverage, coverage, coverage);
        } else if (shapeMode == 5u) {
            // 4-point star / sparkle
            float dist = length(in.uv);
            float a = atan2(in.uv.y, in.uv.x);
            float rays = 0.55 + 0.45 * cos(a * 4.0);
            float starDist = dist / max(rays, 0.22);
            if (starDist > 1.0) { discard_fragment(); }
            float coverage = saturate(1.0 - smoothstep(0.55 - feather * 0.35, 1.0, starDist));
            base = float4(coverage, coverage, coverage, coverage);
        } else {
            // Soft radial sprite (0u)
            float falloff = saturate(1.0 - length(in.uv));
            float coverage = falloff * falloff;
            base = float4(coverage, coverage, coverage, coverage);
        }
        if (uniforms.debugAndDepthFlags.x == ParticleDebugModeWireframe) {
            base = float4(1);
        }
        float alpha = base.a * color.a;
        if (uniforms.modeFlags.y == ParticleBlendModeOpaque) {
            if (alpha < 0.5) { discard_fragment(); }
            float3 unpremultiplied = base.a > 0 ? base.rgb / base.a : base.rgb;
            return float4(min(unpremultiplied * color.rgb, float3(65000.0)), 1.0);
        }
        return float4(min(base.rgb * color.rgb * color.a, float3(65000.0)), alpha);
    }

    struct WireframeOut {
        float4 position [[position]];
    };

    vertex WireframeOut wireframeVertex(
        uint vertexID [[vertex_id]],
        const device float4 *vertices [[buffer(0)]],
        constant WireframeUniforms &uniforms [[buffer(1)]]
    ) {
        return { uniforms.viewProjection * float4(vertices[vertexID].xyz, 1.0) };
    }

    fragment float4 wireframeFragment(constant WireframeUniforms &uniforms [[buffer(0)]]) {
        return uniforms.color;
    }
    """
}
