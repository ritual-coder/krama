import AppKit
import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Per-instance GPU data stored in a single `MTLBuffer` for hardware instancing (up to 1M+ copies).
public struct GPUInstanceData: Sendable {
    public var transform: simd_float4x4
    /// rgb = per-instance tint multiplier, w = scale multiplier
    public var tintAndScale: SIMD4<Float>
    /// xy = normalized [0, 1] UV for sampling `position_map` / `scale_map`, z = hasPosMap, w = hasScaleMap
    public var mapUV: SIMD4<Float>

    public init(
        transform: simd_float4x4 = matrix_identity_float4x4,
        tintAndScale: SIMD4<Float> = SIMD4(1, 1, 1, 1),
        mapUV: SIMD4<Float> = .zero
    ) {
        self.transform = transform
        self.tintAndScale = tintAndScale
        self.mapUV = mapUV
    }
}

/// Implemented by 3D spatial nodes that emit live mesh geometry over a `.geometry` port (`geo`).
@MainActor
public protocol GeometryProvidingNode: AnyObject {
    var outputGeometry: ModelSceneData { get }
    var outputGeometryRevision: UInt64 { get }
}

/// Implemented by 3D spatial modifiers/instancers that consume `.geometry` ports (`geometry`, `target`, `start_cap`, `end_cap`).
@MainActor
public protocol GeometryInputNode: AnyObject {
    func setGeometryInputs(_ geometries: [String: (scene: ModelSceneData, revision: UInt64)])
}

/// Interactive GPU 3D Stage node (`KRAMA_SPEC.md` Phase 9 step 1) supporting USD/USDZ/OBJ/Alembic,
/// glTF 2.0/GLB, PLY, and STL with PBR lighting, procedural IBL, live `Texture` material channels
/// (`baseColor`, `normal`, `roughness`, `metallic`, `emissive`), debug passes, and GPU instancing.
@MainActor
public class Model3DNode: CanvasNode, TextureInputNode, GeometryProvidingNode, StatusBadgeProviding, DefaultValueProviding {
    public static let supportedExtensions: Set<String> = Model3DLoader.supportedExtensions

    public static let inputPortNames: [String] = ["baseColor", "normal", "roughness", "metallic", "emissive"]

    public enum TopologyMode: String, CaseIterable, Sendable {
        case triangles = "Triangles"
        case quads = "Quads"
        case points = "Points"
    }

    public enum ViewportDisplayMode: String, CaseIterable, Sendable {
        case solid = "Solid"
        case wireframe = "Wireframe"
        case solidWireframe = "Solid + Wireframe"
    }

    public let id: NodeID
    public let url: URL
    public internal(set) var scene: ModelSceneData

    let context: RenderContext
    private var vertexBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var pickingBuffersDirty = true
    private var quadEdgeBuffer: MTLBuffer?
    private var quadEdgeCount: Int = 0
    private var gpuInstanceBuffer: MTLBuffer?
    private var gpuInstanceCount: Int = 1
    private var hasCustomGPUInstances: Bool = false
    internal private(set) var gpuInstancesRevision: UInt64 = 1
    internal var instanceWorldBounds: (min: SIMD3<Float>, max: SIMD3<Float>)?
    internal var posMapStrength: Float = 1.0
    private static var globalGeometryRevisionCounter: UInt64 = 100
    internal static func nextGeometryRevision() -> UInt64 {
        globalGeometryRevisionCounter &+= 1
        return globalGeometryRevisionCounter
    }
    public private(set) var outputGeometryRevision: UInt64 = Model3DNode.nextGeometryRevision()
    public var outputGeometry: ModelSceneData { scene }
    internal var currentWiredTextures: [String: MTLTexture] { liveInputTextures }
    /// Optional `Material3DNode` PBR override wired into this object's `material` port.
    public var materialOverride: Material3DDescriptor? {
        didSet {
            if oldValue?.revision != materialOverride?.revision || (oldValue == nil) != (materialOverride == nil) {
                stageDirty = true
            }
        }
    }
    /// Optional `PointMaterialNode` (`pointmat`) override wired into this object's `material` port.
    public var pointMaterialOverride: PointMaterialDescriptor? {
        didSet {
            if oldValue?.revision != pointMaterialOverride?.revision || (oldValue == nil) != (pointMaterialOverride == nil) {
                stageDirty = true
                dirty = true
            }
        }
    }

    private var colorTarget: MTLTexture?
    private var renderSize = (width: 1280, height: 720)

    private var liveInputTextures: [String: MTLTexture] = [:]
    private var customInstanceTransforms: [simd_float4x4]?
    private var dirty = true
    private var stageDirty = true
    private var lastPreviewOptions: SatinStageOptions?
    public private(set) var isLoadingAsync = false
    public private(set) var asyncLoadError: String?
    internal static let maxSatinInstances = 16_384
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()

    /// Local pan target for this model's standalone pane preview camera.
    public var panTarget: SIMD3<Float> = .zero

    // Object Transform parameters (Inspector → Transform + 3D Stage gizmos)
    public var posX: Double = 0
    public var posY: Double = 0
    public var posZ: Double = 0
    public var rotX: Double = 0
    public var rotY: Double = 0
    public var rotZ: Double = 0
    public var uniformScale: Double = 1.0
    public var scaleX: Double = 1.0
    public var scaleY: Double = 1.0
    public var scaleZ: Double = 1.0

    public var worldPosition: SIMD3<Float> {
        SIMD3<Float>(Float(posX), Float(posY), Float(posZ))
    }

    // Camera & Stage parameters
    internal var yaw: Double = 25
    internal var pitch: Double = 18
    internal var distance: Double = 2.6
    internal var fov: Double = 45
    internal var turntable: Bool = false
    internal var turntableSpeed: Double = 24
    internal var autoCenter: Bool = true

    // PBR material parameters
    internal var baseColorHex: String = "#E6E9EF"
    internal var metallic: Double = 0.15
    internal var roughness: Double = 0.42
    internal var emissiveHex: String = "#000000"
    internal var emissiveStrength: Double = 0.0
    internal var iblIntensity: Double = 1.0
    public var visible: Bool = true
    internal var wireframe: Bool = false
    internal var topologyMode: TopologyMode = .triangles
    internal var viewportMode: ViewportDisplayMode = .solid
    internal var doubleSided: Bool = true
    internal var useVertexColors: Bool = true

    // Debug & instancing
    internal var renderPass: String = "lit"
    internal var showGrid: Bool = true
    internal var showAxes: Bool = true
    internal var backgroundHex: String = "#12151C"
    internal var instanceCount: Int = 1
    internal var instanceSpread: Double = 1.6

    public var outputTexture: MTLTexture? { colorTarget }
    public var needsRender: Bool {
        dirty || (turntable && abs(turntableSpeed) > 0.01) || !liveInputTextures.isEmpty || lastPreviewOptions != context.previewStageOptions
    }
    /// Independent dirty flag for the dedicated 3D Stage lens so standalone pane renders
    /// (`render(_:)`) never steal frame-dirty notifications from `Stage3DRenderer`.
    public var needsStageRender: Bool {
        stageDirty || (turntable && abs(turntableSpeed) > 0.01) || !liveInputTextures.isEmpty
    }
    internal func markDirty() {
        dirty = true
        stageDirty = true
    }
    public var statusBadge: String? {
        if isLoadingAsync {
            return "Loading \(url.lastPathComponent)…"
        }
        if let err = asyncLoadError {
            return "Load failed: \(err)"
        }
        let tris = scene.triangleCount
        let triLabel = tris >= 1000 ? String(format: "%.1fK△", Double(tris) / 1000.0) : "\(tris)△"
        let base = "\(scene.formatLabel) · \(triLabel)"
        let totalInst = totalRequestedInstanceCount
        if totalInst > Self.maxSatinInstances {
            return "\(base) · Capped \(Self.maxSatinInstances)/\(totalInst)"
        }
        return base
    }

    public convenience init(id: NodeID, url: URL, context: RenderContext) throws {
        let stdURL = url.standardizedFileURL
        let loadedScene = try Model3DLoader.load(url: stdURL, device: context.device)
        try self.init(id: id, scene: loadedScene, url: stdURL, context: context)
    }

    /// Parses and decodes a 3D model file off the main thread via `Task.detached` (#5), swapping the loaded scene
    /// onto this node on the main actor when complete so large GLB/USD/CAD files never freeze the UI or live outputs.
    public convenience init(
        id: NodeID,
        asyncLoadingURL url: URL,
        context: RenderContext,
        onLoaded: (@MainActor () -> Void)? = nil
    ) throws {
        let stdURL = url.standardizedFileURL
        let ext = stdURL.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw RenderError(description: "unsupported 3D model format '.\(ext)'")
        }
        guard FileManager.default.isReadableFile(atPath: stdURL.path) else {
            throw RenderError(description: "cannot read 3D model file: \(stdURL.lastPathComponent)")
        }
        let placeholder = ModelSceneData(
            vertices: [],
            indices: [],
            submeshes: [],
            materials: [ModelMaterial()],
            minBounds: SIMD3(-0.5, -0.5, -0.5),
            maxBounds: SIMD3(0.5, 0.5, 0.5),
            formatLabel: ext.uppercased()
        )
        try self.init(id: id, scene: placeholder, url: stdURL, context: context)
        self.isLoadingAsync = true
        let device = context.device
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let loaded = try Model3DLoader.load(url: stdURL, device: device)
                await MainActor.run {
                    guard let self else { return }
                    self.replaceLoadedScene(loaded)
                    onLoaded?()
                }
            } catch {
                let msg = (error as? RenderError)?.description ?? error.localizedDescription
                await MainActor.run {
                    guard let self else { return }
                    self.isLoadingAsync = false
                    self.asyncLoadError = msg
                    self.markDirty()
                    onLoaded?()
                }
            }
        }
    }

    internal func replaceLoadedScene(_ loadedScene: ModelSceneData) {
        self.scene = loadedScene
        self.isLoadingAsync = false
        self.asyncLoadError = nil
        self.quadEdgeBuffer = Self.makeQuadEdgeBuffer(device: context.device, indices: loadedScene.quadEdgeIndices)
        self.quadEdgeCount = loadedScene.quadEdgeIndices.count
        self.pickingBuffersDirty = true
        self.outputGeometryRevision = Self.nextGeometryRevision()
        markDirty()
    }

    public init(id: NodeID, scene loadedScene: ModelSceneData, url: URL = URL(fileURLWithPath: "/procedural/shape3d"), context: RenderContext) throws {
        self.id = id
        self.url = url
        self.scene = loadedScene
        self.context = context
        self.quadEdgeBuffer = Self.makeQuadEdgeBuffer(device: context.device, indices: loadedScene.quadEdgeIndices)
        self.quadEdgeCount = loadedScene.quadEdgeIndices.count
        var identityInst = GPUInstanceData()
        self.gpuInstanceBuffer = context.device.makeBuffer(bytes: &identityInst, length: MemoryLayout<GPUInstanceData>.stride, options: .storageModeShared)
        self.gpuInstanceCount = 1
    }

    private static func makeMeshBuffers(device: MTLDevice, scene: ModelSceneData, label: String) throws -> (MTLBuffer, MTLBuffer) {
        let vBytes = max(MemoryLayout<ModelVertex>.stride * scene.vertices.count, 16)
        let iBytes = max(MemoryLayout<UInt32>.stride * scene.indices.count, 4)
        let vb: MTLBuffer? = scene.vertices.isEmpty
            ? device.makeBuffer(length: vBytes, options: .storageModeShared)
            : scene.vertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: vBytes, options: .storageModeShared) }
        let ib: MTLBuffer? = scene.indices.isEmpty
            ? device.makeBuffer(length: iBytes, options: .storageModeShared)
            : scene.indices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: iBytes, options: .storageModeShared) }
        guard let vb, let ib else {
            throw RenderError(description: "failed to allocate Metal mesh buffers for \(label)")
        }
        return (vb, ib)
    }

    private func ensurePickingBuffers() -> (MTLBuffer, MTLBuffer)? {
        if !pickingBuffersDirty, let vb = vertexBuffer, let ib = indexBuffer {
            return (vb, ib)
        }
        guard let (vb, ib) = try? Self.makeMeshBuffers(device: context.device, scene: scene, label: scene.formatLabel) else {
            return nil
        }
        self.vertexBuffer = vb
        self.indexBuffer = ib
        self.pickingBuffersDirty = false
        return (vb, ib)
    }

    private static func makeQuadEdgeBuffer(device: MTLDevice, indices: [UInt32]) -> MTLBuffer? {
        guard !indices.isEmpty else { return nil }
        return indices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: MemoryLayout<UInt32>.stride * indices.count, options: .storageModeShared)
        }
    }

    internal func replaceScene(_ newScene: ModelSceneData) {
        self.scene = newScene
        self.pickingBuffersDirty = true
        self.vertexBuffer = nil
        self.indexBuffer = nil
        self.quadEdgeBuffer = Self.makeQuadEdgeBuffer(device: context.device, indices: newScene.quadEdgeIndices)
        self.quadEdgeCount = newScene.quadEdgeIndices.count
        self.outputGeometryRevision = Self.nextGeometryRevision()
        markDirty()
    }

    /// Uploads a hardware GPU instancing buffer (`GPUInstanceData[]`) for single-draw-call rendering of up to 1M+ copies,
    /// reusing the existing `MTLBuffer` when capacity is sufficient so layout tweaks never re-allocate 48 MB buffers.
    public func setGPUInstances(_ instances: [GPUInstanceData], bounds: (min: SIMD3<Float>, max: SIMD3<Float>)? = nil) {
        let count = max(1, instances.count)
        let data = instances.isEmpty ? [GPUInstanceData()] : instances
        let byteLength = MemoryLayout<GPUInstanceData>.stride * data.count
        let targetBuffer: MTLBuffer? = data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            if let existing = self.gpuInstanceBuffer, existing.length >= byteLength {
                memcpy(existing.contents(), base, byteLength)
                return existing
            }
            return context.device.makeBuffer(bytes: base, length: byteLength, options: .storageModeShared)
        }
        if let buf = targetBuffer {
            self.gpuInstanceBuffer = buf
            self.gpuInstanceCount = count
            self.hasCustomGPUInstances = !instances.isEmpty
            self.instanceWorldBounds = bounds
            self.gpuInstancesRevision &+= 1
            markDirty()
        }
    }

    /// Binds an already-allocated GPU-computed instance buffer directly (zero CPU copy),
    /// used by `CloneNode`'s Metal compute pipeline for picking and bounds.
    internal func bindGPUInstanceBuffer(
        _ buffer: MTLBuffer?,
        count: Int,
        bounds: (min: SIMD3<Float>, max: SIMD3<Float>)?
    ) {
        self.gpuInstanceBuffer = buffer
        self.gpuInstanceCount = max(1, count)
        self.hasCustomGPUInstances = buffer != nil && count > 0
        self.instanceWorldBounds = bounds
        self.gpuInstancesRevision &+= 1
        markDirty()
    }

    internal static func eulerMatrix(rxDeg: Float, ryDeg: Float, rzDeg: Float) -> simd_float4x4 {
        let rx = rxDeg * .pi / 180.0
        let ry = ryDeg * .pi / 180.0
        let rz = rzDeg * .pi / 180.0
        let cx = cos(rx), sx = sin(rx)
        let cy = cos(ry), sy = sin(ry)
        let cz = cos(rz), sz = sin(rz)
        let mx = simd_float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, cx, sx, 0), SIMD4(0, -sx, cx, 0), SIMD4(0, 0, 0, 1))
        let my = simd_float4x4(SIMD4(cy, 0, -sy, 0), SIMD4(0, 1, 0, 0), SIMD4(sy, 0, cy, 0), SIMD4(0, 0, 0, 1))
        let mz = simd_float4x4(SIMD4(cz, sz, 0, 0), SIMD4(-sz, cz, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))
        return mz * my * mx
    }

    /// Total requested instance count across `CloneNode` GPU instances, custom instance transforms, or `instances`.
    public var totalRequestedInstanceCount: Int {
        if hasCustomGPUInstances, gpuInstanceBuffer != nil, gpuInstanceCount > 0 {
            return gpuInstanceCount
        }
        if let custom = customInstanceTransforms, !custom.isEmpty {
            return custom.count
        }
        return max(1, instanceCount)
    }

    /// True when this node should render via Satin's `InstancedMesh` path (`O(1)` check with zero matrix copying).
    internal var wantsInstancingForSatin: Bool {
        if hasCustomGPUInstances, gpuInstanceBuffer != nil, gpuInstanceCount > 0 {
            return true
        }
        if let custom = customInstanceTransforms, !custom.isEmpty {
            return true
        }
        return instanceCount > 1
    }

    /// Returns per-instance local transforms when this node is instanced (`CloneNode`, custom instances, or `instances > 1`),
    /// capped to `maxCount` for interactive PBR instancing bridges.
    internal func currentInstanceMatricesForSatin(maxCount: Int = Model3DNode.maxSatinInstances) -> [simd_float4x4]? {
        if hasCustomGPUInstances, let buf = gpuInstanceBuffer, gpuInstanceCount > 0 {
            let count = min(gpuInstanceCount, maxCount)
            let ptr = buf.contents().bindMemory(to: GPUInstanceData.self, capacity: count)
            var out: [simd_float4x4] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                out.append(ptr[i].transform)
            }
            return out
        }
        if let custom = customInstanceTransforms, !custom.isEmpty {
            return Array(custom.prefix(maxCount))
        }
        if instanceCount > 1 {
            return Array(resolvedInstanceTransforms().prefix(maxCount))
        }
        return nil
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("pos_x", .number(-20...20), "Object X position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "Object Y position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "Object Z position", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "Object X rotation in degrees", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Object Y rotation in degrees", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Object Z rotation in degrees", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("scale", .number(0.01...10.0), "Uniform object scale", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_x", .number(0.01...10.0), "Object X scale multiplier", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_y", .number(0.01...10.0), "Object Y scale multiplier", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_z", .number(0.01...10.0), "Object Z scale multiplier", group: "Transform", step: 0.01, unbounded: true),

            ParamSpec("yaw", .number(-180...180), "Camera orbit azimuth in degrees", group: "Camera", step: 1, unbounded: true),
            ParamSpec("pitch", .number(-89...89), "Camera elevation in degrees", group: "Camera", step: 1),
            ParamSpec("distance", .number(0.4...14.0), "Camera distance from model center", group: "Camera", step: 0.05),
            ParamSpec("fov", .number(20...100), "Vertical field of view in degrees", group: "Camera", step: 1),
            ParamSpec("turntable", .bool, "Continuously spin camera orbit", group: "Camera"),
            ParamSpec("turntable_speed", .number(-180...180), "Turntable speed in degrees/sec", group: "Camera", step: 1),
            ParamSpec("auto_center", .bool, "Center and normalize bounding radius to unit scale", group: "Camera"),

            ParamSpec("base_color", .color, "Base albedo tint (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic factor", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive color (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("emissive_strength", .number(0...5), "Emissive intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "Studio IBL ambient reflection strength", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show this 3D model in Render 3D / 3D Stage (disable for Clone/Array templates)", group: "Material"),
            ParamSpec("wireframe", .bool, "Draw triangle wireframe", group: "Material"),
            ParamSpec("double_sided", .bool, "Render both front and back faces", group: "Material"),
            ParamSpec("vertex_colors", .bool, "Multiply embedded PLY/glTF vertex colors", group: "Material"),
        ]
    }

    public enum CameraPreset: String, CaseIterable, Sendable {
        case perspective, front, back, left, right, top, iso
    }

    public func applyStageSettings(renderPass: String, showGrid: Bool, showAxes: Bool, background: String) {
        let valid = KramaConfig.stageRenderPasses.contains(renderPass) ? renderPass : "lit"
        let bg = RGBColor(hex: background) != nil ? background : "#12151C"
        if self.renderPass != valid || self.showGrid != showGrid || self.showAxes != showAxes || self.backgroundHex != bg {
            self.renderPass = valid
            self.showGrid = showGrid
            self.showAxes = showAxes
            self.backgroundHex = bg
            markDirty()
        }
    }

    public func setCameraPreset(_ preset: CameraPreset) {
        panTarget = .zero
        switch preset {
        case .perspective: yaw = 25; pitch = 18; distance = 2.6
        case .front: yaw = 0; pitch = 0; distance = 2.6
        case .back: yaw = 180; pitch = 0; distance = 2.6
        case .left: yaw = -90; pitch = 0; distance = 2.6
        case .right: yaw = 90; pitch = 0; distance = 2.6
        case .top: yaw = 0; pitch = 88; distance = 2.8
        case .iso: yaw = 45; pitch = 35; distance = 2.8
        }
        dirty = true
    }

    public func panBy(deltaX: Double, deltaY: Double) {
        let yawRad = Float(yaw * .pi / 180.0)
        let pitchRad = Float(pitch * .pi / 180.0)
        let offset = SIMD3<Float>(
            cos(pitchRad) * sin(yawRad),
            sin(pitchRad),
            cos(pitchRad) * cos(yawRad)
        )
        let forward = simd_normalize(-offset)
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
        let up = simd_cross(right, forward)
        let scale = Float(distance) * 0.0022
        panTarget += (-right * Float(deltaX) + up * Float(deltaY)) * scale
        dirty = true
    }

    public func translateBy(_ delta: SIMD3<Float>) {
        posX += Double(delta.x)
        posY += Double(delta.y)
        posZ += Double(delta.z)
        markDirty()
    }

    public func rotateBy(deltaDegrees: SIMD3<Float>) {
        rotX = (rotX + Double(deltaDegrees.x)).truncatingRemainder(dividingBy: 360)
        rotY = (rotY + Double(deltaDegrees.y)).truncatingRemainder(dividingBy: 360)
        rotZ = (rotZ + Double(deltaDegrees.z)).truncatingRemainder(dividingBy: 360)
        markDirty()
    }

    public func scaleUniformlyBy(factor: Double) {
        uniformScale = min(max(uniformScale * factor, 0.01), 100.0)
        markDirty()
    }

    public func scaleAxis(_ axis: Int, factor: Double) {
        switch axis {
        case 0: scaleX = min(max(scaleX * factor, 0.01), 100.0)
        case 1: scaleY = min(max(scaleY * factor, 0.01), 100.0)
        case 2: scaleZ = min(max(scaleZ * factor, 0.01), 100.0)
        default: scaleUniformlyBy(factor: factor)
        }
        markDirty()
    }

    public func normalizedModelMatrix(includeTransform: Bool = true, includeTranslation: Bool = true) -> simd_float4x4 {
        var modelMat = matrix_identity_float4x4
        if autoCenter {
            let scale = 1.0 / scene.radius
            let c = scene.center
            var s = matrix_identity_float4x4
            s.columns.0.x = scale
            s.columns.1.y = scale
            s.columns.2.z = scale
            var t = matrix_identity_float4x4
            t.columns.3 = SIMD4(-c.x, -c.y, -c.z, 1)
            modelMat = s * t
        }
        if includeTransform {
            let sx = Float(max(0.001, uniformScale * scaleX))
            let sy = Float(max(0.001, uniformScale * scaleY))
            let sz = Float(max(0.001, uniformScale * scaleZ))
            let sMat = simd_float4x4(diagonal: SIMD4(sx, sy, sz, 1))
            let rMat = Self.eulerMatrix(rxDeg: Float(rotX), ryDeg: Float(rotY), rzDeg: Float(rotZ))
            var tMat = matrix_identity_float4x4
            if includeTranslation {
                tMat.columns.3 = SIMD4(Float(posX), Float(posY), Float(posZ), 1)
            }
            modelMat = tMat * rMat * sMat * modelMat
        }
        return modelMat
    }

    public func worldBoundingBox(usingTransform: Bool = true) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let m = normalizedModelMatrix(includeTransform: usingTransform)
        let bMin = instanceWorldBounds?.min ?? scene.minBounds
        let bMax = instanceWorldBounds?.max ?? scene.maxBounds
        let corners: [SIMD3<Float>] = [
            SIMD3(bMin.x, bMin.y, bMin.z), SIMD3(bMax.x, bMin.y, bMin.z),
            SIMD3(bMin.x, bMax.y, bMin.z), SIMD3(bMax.x, bMax.y, bMin.z),
            SIMD3(bMin.x, bMin.y, bMax.z), SIMD3(bMax.x, bMin.y, bMax.z),
            SIMD3(bMin.x, bMax.y, bMax.z), SIMD3(bMax.x, bMax.y, bMax.z),
        ]
        var wMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var wMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for c in corners {
            let p = m * SIMD4(c, 1)
            let wp = SIMD3<Float>(p.x, p.y, p.z)
            wMin = simd_min(wMin, wp)
            wMax = simd_max(wMax, wp)
        }
        return (wMin, wMax)
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        switch name {
        case "pos_x", "pos_y", "pos_z": .float(0)
        case "rot_x", "rot_y", "rot_z": .float(0)
        case "scale", "scale_x", "scale_y", "scale_z": .float(1.0)
        case "yaw": .float(25)
        case "pitch": .float(18)
        case "distance": .float(2.6)
        case "fov": .float(45)
        case "turntable": .bool(false)
        case "turntable_speed": .float(24)
        case "auto_center": .bool(true)
        case "base_color": .string("#E6E9EF")
        case "metallic": .float(0.15)
        case "roughness": .float(0.42)
        case "emissive": .string("#000000")
        case "emissive_strength": .float(0)
        case "ibl_intensity": .float(1.0)
        case "visible": .bool(true)
        case "wireframe": .bool(false)
        case "double_sided": .bool(true)
        case "vertex_colors": .bool(true)
        case "render_pass": .string("lit")
        case "show_grid": .bool(true)
        case "show_axes": .bool(true)
        case "background": .string("#12151C")
        case "instance_count": .float(1)
        case "instance_spread": .float(1.6)
        default: nil
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "pos_z": .float(posZ)
        case "rot_x": .float(rotX)
        case "rot_y": .float(rotY)
        case "rot_z": .float(rotZ)
        case "scale": .float(uniformScale)
        case "scale_x": .float(scaleX)
        case "scale_y": .float(scaleY)
        case "scale_z": .float(scaleZ)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "fov": .float(fov)
        case "turntable": .bool(turntable)
        case "turntable_speed": .float(turntableSpeed)
        case "auto_center": .bool(autoCenter)
        case "base_color": .string(baseColorHex)
        case "metallic": .float(metallic)
        case "roughness": .float(roughness)
        case "emissive": .string(emissiveHex)
        case "emissive_strength": .float(emissiveStrength)
        case "ibl_intensity": .float(iblIntensity)
        case "visible": .bool(visible)
        case "wireframe": .bool(wireframe)
        case "double_sided": .bool(doubleSided)
        case "vertex_colors": .bool(useVertexColors)
        case "render_pass": .string(renderPass)
        case "show_grid": .bool(showGrid)
        case "show_axes": .bool(showAxes)
        case "background": .string(backgroundHex)
        case "instance_count": .float(Double(instanceCount))
        case "instance_spread": .float(instanceSpread)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("pos_x", .float(let v)): posX = v
        case ("pos_y", .float(let v)): posY = v
        case ("pos_z", .float(let v)): posZ = v
        case ("rot_x", .float(let v)): rotX = v
        case ("rot_y", .float(let v)): rotY = v
        case ("rot_z", .float(let v)): rotZ = v
        case ("scale", .float(let v)): uniformScale = min(max(v, 0.01), 100)
        case ("scale_x", .float(let v)): scaleX = min(max(v, 0.01), 100)
        case ("scale_y", .float(let v)): scaleY = min(max(v, 0.01), 100)
        case ("scale_z", .float(let v)): scaleZ = min(max(v, 0.01), 100)
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = min(max(v, 0.25), 32)
        case ("fov", .float(let v)): fov = min(max(v, 15), 115)
        case ("turntable", .bool(let b)):
            turntable = b
            lastFrameTime = CACurrentMediaTime()
        case ("turntable_speed", .float(let v)): turntableSpeed = v
        case ("auto_center", .bool(let b)): autoCenter = b
        case ("base_color", .string(let s)): baseColorHex = s
        case ("metallic", .float(let v)): metallic = min(max(v, 0), 1)
        case ("roughness", .float(let v)): roughness = min(max(v, 0.04), 1)
        case ("emissive", .string(let s)): emissiveHex = s
        case ("emissive_strength", .float(let v)): emissiveStrength = max(v, 0)
        case ("ibl_intensity", .float(let v)): iblIntensity = min(max(v, 0), 5)
        case ("visible", .bool(let b)): visible = b
        case ("wireframe", .bool(let b)): wireframe = b
        case ("double_sided", .bool(let b)): doubleSided = b
        case ("vertex_colors", .bool(let b)): useVertexColors = b
        case ("render_pass", .string(let s)): renderPass = s
        case ("show_grid", .bool(let b)): showGrid = b
        case ("show_axes", .bool(let b)): showAxes = b
        case ("background", .string(let s)): backgroundHex = s
        case ("instance_count", .float(let v)):
            instanceCount = Int(clampingRounded: v, to: 1...256)
            gpuInstancesRevision &+= 1
        case ("instance_spread", .float(let v)):
            instanceSpread = max(0, v)
            gpuInstancesRevision &+= 1
        default: return
        }
        markDirty()
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        if textures.isEmpty && liveInputTextures.isEmpty { return }
        liveInputTextures = textures
        markDirty()
    }

    public func setInstanceTransforms(_ transforms: [simd_float4x4]?) {
        customInstanceTransforms = transforms
        gpuInstancesRevision &+= 1
        markDirty()
    }

    public func setPixelSize(width: Int, height: Int) {
        let clamped = (max(64, width), max(64, height))
        guard clamped.0 != renderSize.width || clamped.1 != renderSize.height else { return }
        renderSize = clamped
        colorTarget = nil
        dirty = true
    }

    public func orbitBy(deltaYaw: Double, deltaPitch: Double) {
        yaw = (yaw + deltaYaw).truncatingRemainder(dividingBy: 360)
        pitch = min(max(pitch + deltaPitch, -89), 89)
        dirty = true
    }

    public func zoomBy(delta: Double) {
        distance = min(max(distance * (1.0 + delta), 0.35), 24.0)
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrameTime, 0), 0.1)
        lastFrameTime = now
        if turntable && abs(turntableSpeed) > 0.01 {
            yaw = (yaw + turntableSpeed * dt).truncatingRemainder(dividingBy: 360)
            dirty = true
        }
        let previewOpts = context.previewStageOptions
        if lastPreviewOptions != previewOpts {
            dirty = true
        }
        guard dirty || needsRender || colorTarget == nil else { return }
        dirty = false
        lastPreviewOptions = previewOpts

        guard let colorTex = ensureTargets() else { return }

        var cam = Stage3DCamera()
        cam.yaw = yaw
        cam.pitch = pitch
        cam.distance = distance
        cam.fov = fov
        cam.target = panTarget

        context.sharedSatinPreviewRenderer.render(
            models: [self],
            camera: cam,
            renderPass: renderPass,
            showGrid: showGrid,
            showAxes: showAxes,
            backgroundHex: backgroundHex,
            options: previewOpts,
            fourView: false,
            applyModelTranslation: false,
            preserveUnusedCache: true,
            into: colorTex,
            on: commandBuffer
        )
    }

    func clearDirtyAfterStageDraw() {
        stageDirty = false
    }

    struct PickUniforms {
        var viewProj: simd_float4x4
        var modelMatrix: simd_float4x4
        var idColor: SIMD4<Float>
    }

    func encodeForPicking(into enc: MTLRenderCommandEncoder, viewProj: simd_float4x4, idColor: SIMD4<Float>) {
        guard let (vb, ib) = ensurePickingBuffers() else { return }
        let modelMat = normalizedModelMatrix(includeTransform: true)
        let instBuf: MTLBuffer?
        let drawInstanceCount: Int
        if hasCustomGPUInstances, let buf = gpuInstanceBuffer {
            instBuf = buf
            drawInstanceCount = min(gpuInstanceCount, 65536) // cap pick pass for massive 1M clouds
        } else {
            let legacy = resolvedInstanceTransforms().map { GPUInstanceData(transform: $0) }
            drawInstanceCount = max(1, legacy.count)
            instBuf = legacy.count == 1 ? gpuInstanceBuffer : legacy.withUnsafeBytes {
                guard let base = $0.baseAddress else { return nil }
                return context.device.makeBuffer(bytes: base, length: MemoryLayout<GPUInstanceData>.stride * legacy.count, options: .storageModeShared)
            }
        }
        guard let instBuf else { return }

        enc.setCullMode(.none)
        enc.setTriangleFillMode(.fill)
        enc.setVertexBuffer(vb, offset: 0, index: 0)
        enc.setVertexBuffer(instBuf, offset: 0, index: 2)
        var u = PickUniforms(viewProj: viewProj, modelMatrix: modelMat, idColor: idColor)
        enc.setVertexBytes(&u, length: MemoryLayout<PickUniforms>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<PickUniforms>.stride, index: 0)
        for sub in scene.submeshes where sub.indexCount > 0 {
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: sub.indexCount,
                indexType: .uint32,
                indexBuffer: ib,
                indexBufferOffset: sub.indexOffset * MemoryLayout<UInt32>.stride,
                instanceCount: drawInstanceCount
            )
        }
    }

    private func resolvedInstanceTransforms() -> [simd_float4x4] {
        if let custom = customInstanceTransforms, !custom.isEmpty {
            return Array(custom.prefix(256))
        }
        let n = min(max(instanceCount, 1), 256)
        if n == 1 { return [matrix_identity_float4x4] }
        var out: [simd_float4x4] = []
        out.reserveCapacity(n)
        let cols = max(1, Int(ceil(sqrt(Double(n)))))
        let rows = max(1, Int(ceil(Double(n) / Double(cols))))
        let step = Float(instanceSpread)
        for i in 0..<n {
            let col = i % cols
            let row = i / cols
            let x = (Float(col) - Float(cols - 1) * 0.5) * step
            let z = (Float(row) - Float(rows - 1) * 0.5) * step
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4(x, 0, z, 1)
            out.append(m)
        }
        return out
    }

    private func ensureTargets() -> MTLTexture? {
        if let colorTarget { return colorTarget }
        guard let color = try? context.makeTarget(width: renderSize.width, height: renderSize.height) else { return nil }
        self.colorTarget = color
        return color
    }
}
