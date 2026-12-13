import CoreGraphics
import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Lightweight scene helper descriptor for rendering, picking, marquee-selecting, and gizmo-editing
/// virtual `Camera 3D` and `Light 3D` rigs inside the 3D Stage viewport.
public struct Stage3DSceneHelper: Sendable {
    public enum Kind: Sendable {
        case camera(Camera3DDescriptor)
        case light(Light3DDescriptor)
    }

    public var id: NodeID
    public var kind: Kind
    public var position: SIMD3<Float>
    public var pickRadius: Float

    public init(camera: Camera3DDescriptor) {
        self.id = camera.id
        self.kind = .camera(camera)
        self.position = camera.eyePosition
        self.pickRadius = 0.45
    }

    public init(light: Light3DDescriptor) {
        self.id = light.id
        self.kind = .light(light)
        self.position = light.position
        self.pickRadius = 0.40
    }
}

/// Shared camera for the dedicated multi-model **3D Stage** lens supporting orbit, pan, zoom,
/// standard orthographic/perspective presets, ray unprojection, and point projection.
public struct Stage3DCamera: Sendable, Equatable {
    public var yaw: Double = 25
    public var pitch: Double = 18
    public var distance: Double = 3.2
    public var fov: Double = 45
    public var target: SIMD3<Float> = .zero
    public var turntable: Bool = false
    public var turntableSpeed: Double = 24
    public var roll: Double = 0
    public var orthographic: Bool = false
    public var orthoScale: Double = 4.0
    public var nearClip: Float = 0.05
    public var farClip: Float = 150.0

    public init() {}

    /// Builds a `Stage3DCamera` matching an external `Camera3DDescriptor` (Orbit/Free, Perspective/Ortho, FOV, Roll).
    public static func from(_ desc: Camera3DDescriptor) -> Stage3DCamera {
        var c = Stage3DCamera()
        c.target = desc.target
        let offset = desc.eyePosition - desc.target
        let dist = max(0.1, simd_length(offset))
        c.distance = Double(dist)
        c.yaw = Double(atan2(offset.x, offset.z)) * 180.0 / .pi
        c.pitch = Double(asin(min(max(offset.y / dist, -0.999), 0.999))) * 180.0 / .pi
        c.fov = Double(desc.fov)
        c.roll = Double(desc.rollDegrees)
        c.orthographic = (desc.projection == .orthographic)
        c.orthoScale = Double(desc.orthoScale)
        c.nearClip = desc.near
        c.farClip = desc.far
        return c
    }

    public mutating func orbitBy(deltaYaw: Double, deltaPitch: Double) {
        yaw = (yaw + deltaYaw).truncatingRemainder(dividingBy: 360)
        pitch = min(max(pitch + deltaPitch, -89), 89)
    }

    public mutating func panBy(deltaX: Double, deltaY: Double) {
        let basis = cameraBasis()
        let scale = Float(distance) * 0.0022
        target += (-basis.right * Float(deltaX) + basis.up * Float(deltaY)) * scale
    }

    public mutating func zoomBy(delta: Double) {
        distance = min(max(distance * (1.0 + delta), 0.35), 48.0)
    }

    public mutating func applyPreset(_ preset: Model3DNode.CameraPreset) {
        target = .zero
        switch preset {
        case .perspective: yaw = 25; pitch = 18; distance = 3.2
        case .front: yaw = 0; pitch = 0; distance = 3.2
        case .back: yaw = 180; pitch = 0; distance = 3.2
        case .left: yaw = -90; pitch = 0; distance = 3.2
        case .right: yaw = 90; pitch = 0; distance = 3.2
        case .top: yaw = 0; pitch = 88; distance = 3.6
        case .iso: yaw = 45; pitch = 35; distance = 3.6
        }
    }

    public mutating func frame(boundsMin: SIMD3<Float>, boundsMax: SIMD3<Float>) {
        let center = (boundsMin + boundsMax) * 0.5
        let radius = max(simd_length((boundsMax - boundsMin) * 0.5), 0.5)
        target = center
        let halfFov = max(0.15, fov * 0.5 * .pi / 180.0)
        distance = min(max(Double(radius) / sin(halfFov) * 1.25, 1.2), 36.0)
    }

    public func eyePosition() -> SIMD3<Float> {
        let yawRad = Float(yaw * .pi / 180.0)
        let pitchRad = Float(pitch * .pi / 180.0)
        let d = Float(distance)
        let offset = SIMD3<Float>(
            d * cos(pitchRad) * sin(yawRad),
            d * sin(pitchRad),
            d * cos(pitchRad) * cos(yawRad)
        )
        return target + offset
    }

    public func cameraBasis() -> (forward: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>) {
        let eye = eyePosition()
        let raw = target - eye
        let f = simd_length_squared(raw) > 1e-8 ? simd_normalize(raw) : SIMD3<Float>(0, 0, -1)
        let upHint: SIMD3<Float> = abs(f.y) > 0.995 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
        var r = simd_normalize(simd_cross(f, upHint))
        var u = simd_cross(r, f)
        if abs(roll) > 0.001 {
            let rad = Float(roll * .pi / 180.0)
            let c = cos(rad), s = sin(rad)
            let nr = r * c - u * s
            let nu = r * s + u * c
            r = simd_normalize(nr)
            u = simd_normalize(nu)
        }
        return (f, r, u)
    }

    public func viewProjection(aspect: Float, nearZ: Float = 0.05, farZ: Float = 150.0) -> simd_float4x4 {
        let eye = eyePosition()
        let b = cameraBasis()
        let view = simd_float4x4(
            SIMD4(b.right.x, b.up.x, -b.forward.x, 0),
            SIMD4(b.right.y, b.up.y, -b.forward.y, 0),
            SIMD4(b.right.z, b.up.z, -b.forward.z, 0),
            SIMD4(-simd_dot(b.right, eye), -simd_dot(b.up, eye), simd_dot(b.forward, eye), 1)
        )
        let n = max(0.005, nearClip > 0 ? nearClip : nearZ)
        let f = max(n + 1.0, farClip > n ? farClip : farZ)
        if orthographic {
            let halfH = max(0.05, Float(orthoScale) * 0.5)
            let halfW = halfH * max(aspect, 0.01)
            let proj = simd_float4x4(
                SIMD4(1.0 / halfW, 0, 0, 0),
                SIMD4(0, 1.0 / halfH, 0, 0),
                SIMD4(0, 0, -1.0 / (f - n), 0),
                SIMD4(0, 0, -n / (f - n), 1)
            )
            return proj * view
        }
        let ys = 1.0 / tan(Float(fov * .pi / 180.0) * 0.5)
        let xs = ys / max(aspect, 0.01)
        let zs = f / (n - f)
        let proj = simd_float4x4(
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, n * zs, 0)
        )
        return proj * view
    }

    /// Unprojects a normalized viewport point (`x, y` in `0...1`, top-left origin) into a world ray.
    /// Computed analytically from `eyePosition()` and `cameraBasis()` so picking stays exact at any
    /// orbit angle, zoom level, or large pan offset (no `viewProjection.inverse` precision loss).
    public func unprojectRay(normalizedPoint p: CGPoint, aspect: Float) -> (origin: SIMD3<Float>, dir: SIMD3<Float>) {
        let eye = eyePosition()
        let b = cameraBasis()
        let ndcX = Float(p.x * 2.0 - 1.0)
        let ndcY = Float(1.0 - p.y * 2.0)
        if orthographic {
            let halfH = max(0.05, Float(orthoScale) * 0.5)
            let halfW = halfH * max(aspect, 0.01)
            let origin = eye + b.right * (ndcX * halfW) + b.up * (ndcY * halfH)
            return (origin: origin, dir: b.forward)
        }
        let tanHalfFov = tan(Float(fov * .pi / 180.0) * 0.5)
        let dir = simd_normalize(
            b.forward
            + b.right * (ndcX * tanHalfFov * max(aspect, 0.01))
            + b.up * (ndcY * tanHalfFov)
        )
        return (origin: eye, dir: dir)
    }

    /// Projects a world point into normalized viewport coordinates (`0...1`, top-left origin).
    /// Returns `nil` when behind the camera.
    public func projectPoint(_ world: SIMD3<Float>, aspect: Float) -> CGPoint? {
        let clip = viewProjection(aspect: aspect) * SIMD4<Float>(world, 1)
        guard clip.w > 1e-5 else { return nil }
        let ndc = SIMD3<Float>(clip.x, clip.y, clip.z) / clip.w
        guard ndc.z >= -0.05 && ndc.z <= 1.05 else { return nil }
        return CGPoint(x: Double(ndc.x * 0.5 + 0.5), y: Double(0.5 - ndc.y * 0.5))
    }
}

/// Active interactive transform gizmo mode drawn over selected objects in the 3D Stage.
public enum Stage3DGizmoMode: String, Sendable, Equatable {
    case none, move, rotate, scale
}

/// Active axis constraint during an interactive 3D gizmo drag.
public enum Stage3DGizmoAxis: Int, Sendable, Equatable {
    case x = 0, y = 1, z = 2, free = 3

    public var unitVector: SIMD3<Float> {
        switch self {
        case .x: SIMD3(1, 0, 0)
        case .y: SIMD3(0, 1, 0)
        case .z: SIMD3(0, 0, 1)
        case .free: .zero
        }
    }
}

/// Multi-model Metal renderer + ray/marquee picker + 3D transform gizmos for the dedicated **3D Stage** lens.
@MainActor
public final class Stage3DRenderer {
    private let context: RenderContext
    private let linePipeline: MTLRenderPipelineState
    private let pickPipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let overlayDepthState: MTLDepthStencilState
    private var colorTarget: MTLTexture?
    private var depthTarget: MTLTexture?
    private var pickColorTarget: MTLTexture?
    private var pickDepthTarget: MTLTexture?
    private var renderSize = (width: 1280, height: 720)
    private var satinRenderer: SatinStageRenderer?
    private var msaaSatinRenderer: SatinStageRenderer?
    private var mrtSatinRenderer: SatinStageRenderer?

    public var outputTexture: MTLTexture? { colorTarget }
    public var isSatinIBLReady: Bool { satinRenderer?.isIBLReady ?? false }
    public var isUsingMRT: Bool { satinRenderer?.enablesAOVs ?? false }

    private struct LineVertex {
        var pos: SIMD4<Float>
        var color: SIMD4<Float>
    }

    public init(context: RenderContext) throws {
        self.context = context
        let lib = try context.device.makeLibrary(source: Self.lineMetalSource, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "stageLineVS")
        d.fragmentFunction = lib.makeFunction(name: "stageLineFS")
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        d.colorAttachments[0].isBlendingEnabled = true
        d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        d.depthAttachmentPixelFormat = .depth32Float
        self.linePipeline = try context.device.makeRenderPipelineState(descriptor: d)

        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "stagePickVS")
        pd.fragmentFunction = lib.makeFunction(name: "stagePickFS")
        pd.colorAttachments[0].pixelFormat = .rgba8Unorm
        pd.colorAttachments[0].isBlendingEnabled = false
        pd.depthAttachmentPixelFormat = .depth32Float
        self.pickPipeline = try context.device.makeRenderPipelineState(descriptor: pd)

        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .lessEqual
        depthDesc.isDepthWriteEnabled = true
        guard let ds = context.device.makeDepthStencilState(descriptor: depthDesc) else {
            throw RenderError(description: "failed to create Stage3DRenderer depth state")
        }
        self.depthState = ds

        let overlayDesc = MTLDepthStencilDescriptor()
        overlayDesc.depthCompareFunction = .always
        overlayDesc.isDepthWriteEnabled = false
        guard let ods = context.device.makeDepthStencilState(descriptor: overlayDesc) else {
            throw RenderError(description: "failed to create Stage3DRenderer overlay depth state")
        }
        self.overlayDepthState = ods
    }

    public func setPixelSize(width: Int, height: Int) {
        let clamped = (max(64, width), max(64, height))
        guard clamped.0 != renderSize.width || clamped.1 != renderSize.height else { return }
        renderSize = clamped
        colorTarget = nil
        depthTarget = nil
    }

    /// Computes a non-overlapping initial X position when adding a new model beside existing models.
    public static func suggestedInitialPosition(existingCount: Int) -> SIMD3<Float> {
        guard existingCount > 0 else { return .zero }
        let slot = (existingCount + 1) / 2
        let sign: Float = (existingCount % 2 == 1) ? 1.0 : -1.0
        return SIMD3<Float>(sign * Float(slot) * 2.4, 0, 0)
    }

    /// Returns the world centroid of the currently selected models and camera/light helpers for placing transform gizmos.
    public static func gizmoOrigin(
        for models: [Model3DNode],
        helpers: [Stage3DSceneHelper] = [],
        raymarches: [RaymarchNode] = [],
        selectedIDs: Set<NodeID>
    ) -> SIMD3<Float>? {
        var sum = SIMD3<Float>.zero
        var count = 0
        for m in models where selectedIDs.contains(m.id) {
            sum += m.worldPosition
            count += 1
        }
        for r in raymarches where selectedIDs.contains(r.id) {
            sum += r.worldPosition
            count += 1
        }
        for h in helpers where selectedIDs.contains(h.id) {
            sum += h.position
            count += 1
        }
        guard count > 0 else { return nil }
        return sum / Float(count)
    }

    /// Returns the bounding radius of selected models/raymarches/helpers around `origin` so gizmo handles extend outside the selection.
    public static func gizmoSelectionRadius(
        for models: [Model3DNode],
        helpers: [Stage3DSceneHelper] = [],
        raymarches: [RaymarchNode] = [],
        selectedIDs: Set<NodeID>,
        origin: SIMD3<Float>
    ) -> Float {
        var maxR: Float = 0.45
        for m in models where selectedIDs.contains(m.id) {
            let b = m.worldBoundingBox(usingTransform: true)
            let halfExt = (b.max - b.min) * 0.5
            let center = (b.min + b.max) * 0.5
            let r = simd_length(center - origin) + max(halfExt.x, max(halfExt.y, halfExt.z))
            maxR = max(maxR, r)
        }
        for rm in raymarches where selectedIDs.contains(rm.id) {
            let r = simd_length(rm.worldPosition - origin) + rm.boundingRadius
            maxR = max(maxR, r)
        }
        for h in helpers where selectedIDs.contains(h.id) {
            let r = simd_length(h.position - origin) + h.pickRadius
            maxR = max(maxR, r)
        }
        return min(max(maxR, 0.45), 8.0)
    }

    /// Adaptive gizmo world radius: stays clearly outside the selected mesh without reaching
    /// across into neighboring models when zoomed out.
    public static func gizmoLength(origin: SIMD3<Float>, selectedRadius: Float = 1.0, camera: Stage3DCamera) -> Float {
        let camDist = simd_length(camera.eyePosition() - origin)
        let minLen = max(0.68, selectedRadius * 1.12)
        let maxLen = max(selectedRadius * 1.55, 1.70)
        return min(max(minLen, camDist * 0.15), maxLen)
    }

    /// Hit-tests the 3D Move/Rotate/Scale gizmo at a normalized viewport point (`0...1`, top-left origin).
    public static func pickGizmoAxis(
        atNormalizedPoint pt: CGPoint,
        origin: SIMD3<Float>,
        selectedRadius: Float = 1.0,
        mode: Stage3DGizmoMode,
        camera: Stage3DCamera,
        aspect: Float
    ) -> Stage3DGizmoAxis? {
        guard mode != .none else { return nil }
        let len = gizmoLength(origin: origin, selectedRadius: selectedRadius, camera: camera)
        let asp = Double(max(aspect, 0.1))
        let toIso: (CGPoint) -> CGPoint = { CGPoint(x: $0.x * asp, y: $0.y) }
        let pIso = toIso(pt)

        // Check center handle first for free view-plane move / uniform scale.
        if (mode == .move || mode == .scale),
           let cProj = camera.projectPoint(origin, aspect: aspect),
           hypot(pIso.x - cProj.x * asp, pIso.y - cProj.y) < 0.022 {
            return .free
        }

        let threshold: Double = 0.030
        var bestAxis: Stage3DGizmoAxis?
        var bestDist = threshold

        let axes: [Stage3DGizmoAxis] = [.x, .y, .z]
        switch mode {
        case .move, .scale:
            guard let p0 = camera.projectPoint(origin, aspect: aspect) else { return nil }
            let a0 = toIso(p0)
            let tipReach: Float = mode == .move ? 1.10 : 1.08
            for axis in axes {
                guard let p1 = camera.projectPoint(origin + axis.unitVector * (len * tipReach), aspect: aspect) else { continue }
                let a1 = toIso(p1)
                let d = distancePointToSegment(pIso, a0, a1)
                if d < bestDist {
                    bestDist = d
                    bestAxis = axis
                }
            }
        case .rotate:
            let radius = len * 0.92
            let steps = 48
            for axis in axes {
                let (u, v) = orthonormalPlane(for: axis.unitVector)
                var prev: CGPoint?
                for s in 0...steps {
                    let a = Float(s) / Float(steps) * .pi * 2.0
                    let w = origin + (u * cos(a) + v * sin(a)) * radius
                    let cur = camera.projectPoint(w, aspect: aspect).map(toIso)
                    if let p0 = prev, let p1 = cur {
                        let d = distancePointToSegment(pIso, p0, p1)
                        if d < bestDist {
                            bestDist = d
                            bestAxis = axis
                        }
                    }
                    prev = cur
                }
            }
        case .none:
            return nil
        }
        return bestAxis
    }

    /// Projects a screen-space pixel drag `(dx, dy)` (y down) onto a constrained world axis.
    public static func axisDragDelta(
        axis: Stage3DGizmoAxis,
        origin: SIMD3<Float>,
        selectedRadius: Float = 1.0,
        deltaX: Double,
        deltaY: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        camera: Stage3DCamera
    ) -> Float {
        let aspect = Float(max(viewportWidth, 1) / max(viewportHeight, 1))
        let len = gizmoLength(origin: origin, selectedRadius: selectedRadius, camera: camera)
        guard let p0 = camera.projectPoint(origin, aspect: aspect),
              let p1 = camera.projectPoint(origin + axis.unitVector * len, aspect: aspect) else {
            return Float(deltaX) * 0.01
        }
        let sx = (p1.x - p0.x) * viewportWidth
        let sy = (p1.y - p0.y) * viewportHeight
        let segLenSq = sx * sx + sy * sy
        guard segLenSq > 1.0 else { return Float(deltaX) * 0.01 }
        let proj = (deltaX * sx + deltaY * sy) / segLenSq
        return Float(proj) * len
    }

    /// Computes intuitive rotation delta (degrees) around `axis` from a screen-space drag at `normPt`.
    public static func rotateDragDegrees(
        axis: Stage3DGizmoAxis,
        origin: SIMD3<Float>,
        atNormalizedPoint normPt: CGPoint,
        deltaX: Double,
        deltaY: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        camera: Stage3DCamera
    ) -> Float {
        let aspect = Float(max(viewportWidth, 1) / max(viewportHeight, 1))
        guard let center = camera.projectPoint(origin, aspect: aspect) else {
            return Float(deltaX) * 0.6
        }
        // Tangent around projected center in pixel space, signed by whether axis points toward camera.
        let cx = center.x * viewportWidth
        let cy = center.y * viewportHeight
        let px = normPt.x * viewportWidth
        let py = normPt.y * viewportHeight
        let rx = px - cx
        let ry = py - cy
        let rLen = hypot(rx, ry)
        let toCam = simd_normalize(camera.eyePosition() - origin)
        let sign: Double = simd_dot(axis.unitVector, toCam) >= 0 ? -1.0 : 1.0
        if rLen > 8.0 {
            let tx = -ry / rLen
            let ty = rx / rLen
            return Float((deltaX * tx + deltaY * ty) * 0.7 * sign)
        }
        return Float((deltaX - deltaY) * 0.55)
    }

    private static func distancePointToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let abx = b.x - a.x, aby = b.y - a.y
        let lenSq = abx * abx + aby * aby
        if lenSq < 1e-9 { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq, 0), 1)
        return hypot(p.x - (a.x + t * abx), p.y - (a.y + t * aby))
    }

    private static func orthonormalPlane(for axis: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let ref: SIMD3<Float> = abs(axis.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, ref))
        let v = simd_cross(axis, u)
        return (u, v)
    }

    /// Ray-AABB slab intersection returning nearest positive hit distance along the ray.
    public static func rayIntersectsAABB(
        origin: SIMD3<Float>,
        dir: SIMD3<Float>,
        minB: SIMD3<Float>,
        maxB: SIMD3<Float>
    ) -> Float? {
        var tMin: Float = 0.0
        var tMax: Float = .greatestFiniteMagnitude
        for axis in 0..<3 {
            let d = dir[axis]
            let o = origin[axis]
            if abs(d) < 1e-7 {
                if o < minB[axis] || o > maxB[axis] { return nil }
            } else {
                let invD = 1.0 / d
                var t1 = (minB[axis] - o) * invD
                var t2 = (maxB[axis] - o) * invD
                if t1 > t2 { swap(&t1, &t2) }
                tMin = max(tMin, t1)
                tMax = min(tMax, t2)
                if tMin > tMax { return nil }
            }
        }
        return tMin >= 0 ? tMin : nil
    }

    /// Returns all models whose tight local-space OBB intersects the ray at `point`, sorted nearest-first.
    private static func pickOBBCandidates(
        atNormalizedPoint point: CGPoint,
        models: [Model3DNode],
        camera: Stage3DCamera,
        aspect: Float
    ) -> [(model: Model3DNode, worldT: Float)] {
        let ray = camera.unprojectRay(normalizedPoint: point, aspect: aspect)
        var hits: [(model: Model3DNode, worldT: Float)] = []
        for model in models {
            let modelMat = model.normalizedModelMatrix(includeTransform: true)
            let det = simd_determinant(modelMat)
            if abs(det) > 1e-8 {
                let invM = modelMat.inverse
                let lo4 = invM * SIMD4<Float>(ray.origin, 1)
                let ld4 = invM * SIMD4<Float>(ray.dir, 0)
                let localOrigin = SIMD3<Float>(lo4.x, lo4.y, lo4.z)
                let localDirRaw = SIMD3<Float>(ld4.x, ld4.y, ld4.z)
                let localDirLen = simd_length(localDirRaw)
                if localDirLen > 1e-7 {
                    let localDir = localDirRaw / localDirLen
                    let pad = SIMD3<Float>(repeating: max(model.scene.radius * 0.04, 0.008))
                    if let localT = rayIntersectsAABB(
                        origin: localOrigin,
                        dir: localDir,
                        minB: model.scene.minBounds - pad,
                        maxB: model.scene.maxBounds + pad
                    ) {
                        hits.append((model, localT / localDirLen))
                    }
                    continue
                }
            }
            let box = model.worldBoundingBox(usingTransform: true)
            let pad = SIMD3<Float>(repeating: max(0.04, Float(camera.distance) * 0.012))
            if let hitT = rayIntersectsAABB(origin: ray.origin, dir: ray.dir, minB: box.min - pad, maxB: box.max + pad) {
                hits.append((model, hitT))
            }
        }
        hits.sort { $0.worldT < $1.worldT }
        return hits
    }

    /// Picks the closest model under a normalized viewport point (`0...1`, top-left origin)
    /// using tight **local-space OBB** ray intersection (never balloons when rotated).
    public static func pickModel(
        atNormalizedPoint point: CGPoint,
        models: [Model3DNode],
        camera: Stage3DCamera,
        aspect: Float
    ) -> NodeID? {
        pickOBBCandidates(atNormalizedPoint: point, models: models, camera: camera, aspect: aspect).first?.model.id
    }

    /// Returns all models whose projected screen-space bounding box intersects `normalizedRect` (`0...1`, top-left origin).
    public static func modelsInMarquee(
        _ normalizedRect: CGRect,
        models: [Model3DNode],
        camera: Stage3DCamera,
        aspect: Float
    ) -> Set<NodeID> {
        let rect = normalizedRect.standardized
        var hits: Set<NodeID> = []
        for model in models {
            let box = model.worldBoundingBox(usingTransform: true)
            let corners: [SIMD3<Float>] = [
                SIMD3(box.min.x, box.min.y, box.min.z), SIMD3(box.max.x, box.min.y, box.min.z),
                SIMD3(box.min.x, box.max.y, box.min.z), SIMD3(box.max.x, box.max.y, box.min.z),
                SIMD3(box.min.x, box.min.y, box.max.z), SIMD3(box.max.x, box.min.y, box.max.z),
                SIMD3(box.min.x, box.max.y, box.max.z), SIMD3(box.max.x, box.max.y, box.max.z),
                (box.min + box.max) * 0.5,
            ]
            var minX = Double.greatestFiniteMagnitude, maxX = -Double.greatestFiniteMagnitude
            var minY = Double.greatestFiniteMagnitude, maxY = -Double.greatestFiniteMagnitude
            var projectedAny = false
            for c in corners {
                if let sp = camera.projectPoint(c, aspect: aspect) {
                    projectedAny = true
                    minX = min(minX, sp.x); maxX = max(maxX, sp.x)
                    minY = min(minY, sp.y); maxY = max(maxY, sp.y)
                }
            }
            guard projectedAny else { continue }
            let screenBox = CGRect(x: minX, y: minY, width: max(0.0001, maxX - minX), height: max(0.0001, maxY - minY))
            if screenBox.intersects(rect) {
                hits.insert(model.id)
            }
        }
        return hits
    }

    /// Picks the closest visible Camera 3D or Light 3D helper under a normalized viewport point (`0...1`, top-left origin).
    public static func pickHelper(
        atNormalizedPoint point: CGPoint,
        helpers: [Stage3DSceneHelper],
        camera: Stage3DCamera,
        aspect: Float
    ) -> NodeID? {
        let asp = Double(max(aspect, 0.1))
        let pIso = CGPoint(x: point.x * asp, y: point.y)
        let eye = camera.eyePosition()
        var bestID: NodeID?
        var bestScore = Double.greatestFiniteMagnitude
        let screenRadius: Double = 0.045
        for h in helpers {
            guard let sp = camera.projectPoint(h.position, aspect: aspect) else { continue }
            let d = hypot(pIso.x - sp.x * asp, pIso.y - sp.y)
            guard d <= screenRadius else { continue }
            let depth = Double(simd_length(h.position - eye))
            let score = d + depth * 0.0005
            if score < bestScore {
                bestScore = score
                bestID = h.id
            }
        }
        return bestID
    }

    /// Returns all Camera 3D and Light 3D helpers whose projected center falls inside `normalizedRect`.
    public static func helpersInMarquee(
        _ normalizedRect: CGRect,
        helpers: [Stage3DSceneHelper],
        camera: Stage3DCamera,
        aspect: Float
    ) -> Set<NodeID> {
        let rect = normalizedRect.standardized
        var hits: Set<NodeID> = []
        for h in helpers {
            if let sp = camera.projectPoint(h.position, aspect: aspect), rect.contains(sp) {
                hits.insert(h.id)
            }
        }
        return hits
    }

    public func render(
        models: [Model3DNode],
        splats: [SplatNode] = [],
        raymarches: [RaymarchNode] = [],
        lights: [Light3DDescriptor] = [],
        environment: Environment3DDescriptor? = nil,
        helpers: [Stage3DSceneHelper] = [],
        selectedIDs: Set<NodeID>,
        primarySelectedID: NodeID?,
        camera: Stage3DCamera,
        cameraOverride: Camera3DDescriptor? = nil,
        gizmoMode: Stage3DGizmoMode = .none,
        activeGizmoAxis: Stage3DGizmoAxis? = nil,
        renderPass: String,
        satinOptions: SatinStageOptions = SatinStageOptions(),
        showGrid: Bool,
        showAxes: Bool,
        backgroundHex: String,
        accentColor: KramaCore.RGBColor,
        fourView: Bool = false,
        on commandBuffer: MTLCommandBuffer
    ) {
        guard let colorTex = ensureTargets(), let depthTex = depthTarget else { return }

        let w = colorTex.width
        let h = colorTex.height
        let nearZ: Float = 0.05
        let farZ: Float = 150.0

        func makeOrthoCam(yaw: Double, pitch: Double) -> Stage3DCamera {
            var c = camera
            c.yaw = yaw
            c.pitch = pitch
            return c
        }

        let viewSpecs: [(vp: MTLViewport, scissor: MTLScissorRect, cam: Stage3DCamera, showGizmo: Bool)]
        if fourView && w >= 4 && h >= 4 {
            let hw = w / 2
            let hh = h / 2
            viewSpecs = [
                (MTLViewport(originX: 0, originY: 0, width: Double(hw), height: Double(hh), znear: 0, zfar: 1),
                 MTLScissorRect(x: 0, y: 0, width: hw, height: hh), camera, true),
                (MTLViewport(originX: Double(hw), originY: 0, width: Double(w - hw), height: Double(hh), znear: 0, zfar: 1),
                 MTLScissorRect(x: hw, y: 0, width: w - hw, height: hh), makeOrthoCam(yaw: 0, pitch: 89), false),
                (MTLViewport(originX: 0, originY: Double(hh), width: Double(hw), height: Double(h - hh), znear: 0, zfar: 1),
                 MTLScissorRect(x: 0, y: hh, width: hw, height: h - hh), makeOrthoCam(yaw: 0, pitch: 0), false),
                (MTLViewport(originX: Double(hw), originY: Double(hh), width: Double(w - hw), height: Double(h - hh), znear: 0, zfar: 1),
                 MTLScissorRect(x: hw, y: hh, width: w - hw, height: h - hh), makeOrthoCam(yaw: 90, pitch: 0), false),
            ]
        } else {
            viewSpecs = [
                (MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1),
                 MTLScissorRect(x: 0, y: 0, width: w, height: h), camera, true),
            ]
        }

        // Prebuild selection box wireframe & Camera/Light 3D viewport helpers once for all views
        var selLines: [LineVertex] = []
        let primaryCol = SIMD4<Float>(Float(accentColor.r), Float(accentColor.g), Float(accentColor.b), 1.0)
        let secondaryCol = SIMD4<Float>(Float(accentColor.r), Float(accentColor.g), Float(accentColor.b), 0.65)
        for model in models where selectedIDs.contains(model.id) {
            let box = model.worldBoundingBox(usingTransform: true)
            let pad = SIMD3<Float>(repeating: 0.03)
            appendBoxWireframe(minB: box.min - pad, maxB: box.max + pad,
                               color: model.id == primarySelectedID ? primaryCol : secondaryCol,
                               into: &selLines)
        }
        for rm in raymarches where rm.visible && selectedIDs.contains(rm.id) {
            let box = rm.worldBoundingBox()
            let pad = SIMD3<Float>(repeating: 0.03)
            appendBoxWireframe(minB: box.min - pad, maxB: box.max + pad,
                               color: rm.id == primarySelectedID ? primaryCol : secondaryCol,
                               into: &selLines)
        }
        for helper in helpers {
            appendHelperWireframe(
                helper,
                selected: selectedIDs.contains(helper.id),
                primary: helper.id == primarySelectedID,
                accentColor: primaryCol,
                into: &selLines
            )
        }
        let selBuf = !selLines.isEmpty ? makeTransientBuffer(selLines) : nil

        // Satin PBR engine (4× MSAA Linear HDR by default, automatically switching to 1× MRT when SSAO/SSGI/MB/Deferred is active),
        // keeping both renderers alive after first use so toggling post-FX never stalls or dark-flashes IBL (#5).
        let wantsMRT = satinOptions.needsMRT
        let satin: SatinStageRenderer
        if wantsMRT {
            if let existing = mrtSatinRenderer {
                satin = existing
            } else {
                let created = SatinStageRenderer(context: context, sampleCount: 1, enableAOVs: true)
                mrtSatinRenderer = created
                satin = created
            }
        } else {
            if let existing = msaaSatinRenderer {
                satin = existing
            } else {
                let created = SatinStageRenderer(context: context, sampleCount: 4, enableAOVs: false)
                msaaSatinRenderer = created
                satin = created
            }
        }
        satinRenderer = satin
        context.previewStageOptions = SatinStageOptions(
            shadows: true,
            ibl: true,
            studioFloor: false,
            showSkybox: false,
            exposure: satinOptions.exposure,
            tonemapMode: satinOptions.tonemapMode,
            bloom: satinOptions.bloom,
            bloomIntensity: satinOptions.bloomIntensity,
            bloomThreshold: satinOptions.bloomThreshold,
            bloomRadius: satinOptions.bloomRadius
        )
        satin.render(
            models: models,
            splats: splats,
            raymarches: raymarches,
            lights: lights,
            environment: environment,
            camera: camera,
            cameraOverride: fourView ? nil : cameraOverride,
            renderPass: renderPass,
            showGrid: showGrid,
            showAxes: showAxes,
            backgroundHex: backgroundHex,
            options: satinOptions,
            fourView: fourView,
            into: colorTex,
            on: commandBuffer
        )

        // Overlay pass for selection wireframes, Camera/Light helpers, and solid interactive 3D gizmos
        let hasGizmo = gizmoMode != .none && Self.gizmoOrigin(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: selectedIDs) != nil
        if selBuf != nil || hasGizmo {
            let overlayPass = MTLRenderPassDescriptor()
            overlayPass.colorAttachments[0].texture = colorTex
            overlayPass.colorAttachments[0].loadAction = .load
            overlayPass.colorAttachments[0].storeAction = .store
            overlayPass.depthAttachment.texture = depthTex
            overlayPass.depthAttachment.loadAction = .clear
            overlayPass.depthAttachment.storeAction = .dontCare
            overlayPass.depthAttachment.clearDepth = 1.0
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: overlayPass) {
                for spec in viewSpecs {
                    enc.setViewport(spec.vp)
                    enc.setScissorRect(spec.scissor)
                    let aspect = Float(spec.vp.width) / Float(max(1.0, spec.vp.height))
                    let viewProj = spec.cam.viewProjection(aspect: aspect, nearZ: nearZ, farZ: farZ)
                    if let selBuf, !selLines.isEmpty {
                        enc.setDepthStencilState(overlayDepthState)
                        enc.setRenderPipelineState(linePipeline)
                        enc.setCullMode(.none)
                        enc.setTriangleFillMode(.fill)
                        var vp = viewProj
                        enc.setVertexBuffer(selBuf, offset: 0, index: 0)
                        enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                        enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: selLines.count)
                    }
                    if spec.showGizmo, gizmoMode != .none, let origin = Self.gizmoOrigin(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: selectedIDs) {
                        let selRad = Self.gizmoSelectionRadius(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: selectedIDs, origin: origin)
                        let len = Self.gizmoLength(origin: origin, selectedRadius: selRad, camera: spec.cam)
                        var gizmoTris: [LineVertex] = []
                        appendSolidGizmo(mode: gizmoMode, origin: origin, length: len,
                                         activeAxis: activeGizmoAxis, into: &gizmoTris)
                        if !gizmoTris.isEmpty, let gizmoBuf = makeTransientBuffer(gizmoTris) {
                            enc.setDepthStencilState(overlayDepthState)
                            enc.setRenderPipelineState(linePipeline)
                            enc.setCullMode(.none)
                            enc.setTriangleFillMode(.fill)
                            var vp = viewProj
                            enc.setVertexBuffer(gizmoBuf, offset: 0, index: 0)
                            enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: gizmoTris.count)
                        }
                    }
                }
                enc.endEncoding()
            }
        }

        for model in models {
            model.clearDirtyAfterStageDraw()
        }
    }

    private func makeTransientBuffer(_ verts: [LineVertex]) -> MTLBuffer? {
        let byteLen = MemoryLayout<LineVertex>.stride * verts.count
        guard byteLen > 0 else { return nil }
        return verts.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return nil }
            return context.device.makeBuffer(bytes: ptr, length: byteLen, options: .storageModeShared)
        }
    }

    private func appendSolidGizmo(
        mode: Stage3DGizmoMode,
        origin: SIMD3<Float>,
        length: Float,
        activeAxis: Stage3DGizmoAxis?,
        into out: inout [LineVertex]
    ) {
        let axisSpecs: [(Stage3DGizmoAxis, SIMD4<Float>)] = [
            (.x, SIMD4(0.98, 0.28, 0.30, 0.96)),
            (.y, SIMD4(0.24, 0.92, 0.44, 0.96)),
            (.z, SIMD4(0.30, 0.60, 1.00, 0.96)),
        ]
        let highlight = SIMD4<Float>(1.0, 0.92, 0.28, 1.0)
        let centerCol = activeAxis == .free ? highlight : SIMD4<Float>(0.94, 0.96, 1.0, 0.92)

        switch mode {
        case .move:
            for (axis, baseCol) in axisSpecs {
                let isHot = activeAxis == axis
                let col = isHot ? highlight : baseCol
                let dir = axis.unitVector
                let shaftR = length * (isHot ? 0.028 : 0.020)
                let headR = length * (isHot ? 0.082 : 0.068)
                let start = origin + dir * (length * 0.11)
                let neck = origin + dir * (length * 0.82)
                let tip = origin + dir * (length * 1.08)
                appendCylinder(from: start, to: neck, radius: shaftR, segments: 8, color: col, into: &out)
                appendCone(base: neck, tip: tip, radius: headR, segments: 10, color: col, into: &out)
            }
            appendSolidCube(center: origin, halfSize: length * (activeAxis == .free ? 0.095 : 0.075), color: centerCol, into: &out)
        case .scale:
            for (axis, baseCol) in axisSpecs {
                let isHot = activeAxis == axis
                let col = isHot ? highlight : baseCol
                let dir = axis.unitVector
                let shaftR = length * (isHot ? 0.028 : 0.020)
                let cubeHalf = length * (isHot ? 0.078 : 0.062)
                let start = origin + dir * (length * 0.11)
                let tip = origin + dir * (length * 0.96)
                appendCylinder(from: start, to: tip, radius: shaftR, segments: 8, color: col, into: &out)
                appendSolidCube(center: tip, halfSize: cubeHalf, color: col, into: &out)
            }
            appendSolidCube(center: origin, halfSize: length * (activeAxis == .free ? 0.095 : 0.078), color: centerCol, into: &out)
        case .rotate:
            let radius = length * 0.92
            let steps = 48
            for (axis, baseCol) in axisSpecs {
                let isHot = activeAxis == axis
                let col = isHot ? highlight : baseCol
                let halfW = length * (isHot ? 0.036 : 0.022)
                let (u, v) = Self.orthonormalPlane(for: axis.unitVector)
                let n = axis.unitVector
                for s in 0..<steps {
                    let a0 = Float(s) / Float(steps) * .pi * 2.0
                    let a1 = Float(s + 1) / Float(steps) * .pi * 2.0
                    let r0 = u * cos(a0) + v * sin(a0)
                    let r1 = u * cos(a1) + v * sin(a1)
                    // In-plane ribbon band (visible face-on)
                    let i0 = origin + r0 * (radius - halfW)
                    let o0 = origin + r0 * (radius + halfW)
                    let i1 = origin + r1 * (radius - halfW)
                    let o1 = origin + r1 * (radius + halfW)
                    appendQuad(i0, o0, o1, i1, color: col, into: &out)
                    // Perpendicular ribbon band (visible edge-on!)
                    let b0 = origin + r0 * radius - n * halfW
                    let t0 = origin + r0 * radius + n * halfW
                    let b1 = origin + r1 * radius - n * halfW
                    let t1 = origin + r1 * radius + n * halfW
                    appendQuad(b0, t0, t1, b1, color: col, into: &out)
                }
            }
            appendSolidCube(center: origin, halfSize: length * 0.052, color: centerCol, into: &out)
        case .none:
            break
        }
    }

    private func appendQuad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, color: SIMD4<Float>, into out: inout [LineVertex]) {
        out.append(LineVertex(pos: SIMD4(a, 1), color: color))
        out.append(LineVertex(pos: SIMD4(b, 1), color: color))
        out.append(LineVertex(pos: SIMD4(c, 1), color: color))
        out.append(LineVertex(pos: SIMD4(a, 1), color: color))
        out.append(LineVertex(pos: SIMD4(c, 1), color: color))
        out.append(LineVertex(pos: SIMD4(d, 1), color: color))
    }

    private func appendCylinder(from a: SIMD3<Float>, to b: SIMD3<Float>, radius: Float, segments: Int, color: SIMD4<Float>, into out: inout [LineVertex]) {
        let dir = simd_normalize(b - a)
        let (u, v) = Self.orthonormalPlane(for: dir)
        for s in 0..<segments {
            let t0 = Float(s) / Float(segments) * .pi * 2.0
            let t1 = Float(s + 1) / Float(segments) * .pi * 2.0
            let o0 = (u * cos(t0) + v * sin(t0)) * radius
            let o1 = (u * cos(t1) + v * sin(t1)) * radius
            appendQuad(a + o0, a + o1, b + o1, b + o0, color: color, into: &out)
        }
    }

    private func appendCone(base: SIMD3<Float>, tip: SIMD3<Float>, radius: Float, segments: Int, color: SIMD4<Float>, into out: inout [LineVertex]) {
        let dir = simd_normalize(tip - base)
        let (u, v) = Self.orthonormalPlane(for: dir)
        let shade = SIMD4<Float>(color.x * 0.84, color.y * 0.84, color.z * 0.84, color.w)
        for s in 0..<segments {
            let t0 = Float(s) / Float(segments) * .pi * 2.0
            let t1 = Float(s + 1) / Float(segments) * .pi * 2.0
            let p0 = base + (u * cos(t0) + v * sin(t0)) * radius
            let p1 = base + (u * cos(t1) + v * sin(t1)) * radius
            out.append(LineVertex(pos: SIMD4(p0, 1), color: color))
            out.append(LineVertex(pos: SIMD4(p1, 1), color: color))
            out.append(LineVertex(pos: SIMD4(tip, 1), color: color))
            // Base cap
            out.append(LineVertex(pos: SIMD4(base, 1), color: shade))
            out.append(LineVertex(pos: SIMD4(p1, 1), color: shade))
            out.append(LineVertex(pos: SIMD4(p0, 1), color: shade))
        }
    }

    private func appendSolidCube(center: SIMD3<Float>, halfSize h: Float, color: SIMD4<Float>, into out: inout [LineVertex]) {
        let p = [
            center + SIMD3(-h, -h, -h), center + SIMD3( h, -h, -h),
            center + SIMD3( h,  h, -h), center + SIMD3(-h,  h, -h),
            center + SIMD3(-h, -h,  h), center + SIMD3( h, -h,  h),
            center + SIMD3( h,  h,  h), center + SIMD3(-h,  h,  h),
        ]
        let shade = SIMD4<Float>(color.x * 0.82, color.y * 0.82, color.z * 0.82, color.w)
        appendQuad(p[4], p[5], p[6], p[7], color: color, into: &out) // +Z
        appendQuad(p[1], p[0], p[3], p[2], color: shade, into: &out) // -Z
        appendQuad(p[5], p[1], p[2], p[6], color: color, into: &out) // +X
        appendQuad(p[0], p[4], p[7], p[3], color: shade, into: &out) // -X
        appendQuad(p[3], p[2], p[6], p[7], color: color, into: &out) // +Y
        appendQuad(p[0], p[1], p[5], p[4], color: shade, into: &out) // -Y
    }

    private func appendBoxWireframe(minB: SIMD3<Float>, maxB: SIMD3<Float>, color: SIMD4<Float>, into out: inout [LineVertex]) {
        let c: [SIMD3<Float>] = [
            SIMD3(minB.x, minB.y, minB.z), SIMD3(maxB.x, minB.y, minB.z),
            SIMD3(maxB.x, maxB.y, minB.z), SIMD3(minB.x, maxB.y, minB.z),
            SIMD3(minB.x, minB.y, maxB.z), SIMD3(maxB.x, minB.y, maxB.z),
            SIMD3(maxB.x, maxB.y, maxB.z), SIMD3(minB.x, maxB.y, maxB.z),
        ]
        let edges = [
            (0, 1), (1, 2), (2, 3), (3, 0),
            (4, 5), (5, 6), (6, 7), (7, 4),
            (0, 4), (1, 5), (2, 6), (3, 7),
        ]
        for (a, b) in edges {
            out.append(LineVertex(pos: SIMD4(c[a], 1), color: color))
            out.append(LineVertex(pos: SIMD4(c[b], 1), color: color))
        }
    }

    /// Hybrid broad-phase OBB + GPU pixel-exact object-ID picking:
    /// - Empty-space clicks return in < 0.01 ms with zero GPU stall.
    /// - Single non-overlapping OBB clicks return instantly without blocking the main thread on high-poly GLBs.
    /// - Overlapping OBBs disambiguate with a lightweight 256 px GPU ID pass over ONLY the hit candidates,
    ///   with OBB fallback for sparse point clouds / hollow wireframes.
    public func pickModelOnGPU(
        atNormalizedPoint point: CGPoint,
        models: [Model3DNode],
        camera: Stage3DCamera,
        aspect: Float
    ) -> NodeID? {
        guard !models.isEmpty else { return nil }
        let candidates = Self.pickOBBCandidates(atNormalizedPoint: point, models: models, camera: camera, aspect: aspect)
        if candidates.isEmpty { return nil }
        if candidates.count == 1 { return candidates[0].model.id }

        let hitModels = candidates.map(\.model)
        let clampedAspect = max(aspect, 0.05)
        let pickW = 256
        let pickH = max(64, Int((Float(pickW) / clampedAspect).rounded()))
        guard let (idTex, depthTex) = ensurePickTargets(width: pickW, height: pickH),
              let cmd = context.queue.makeCommandBuffer() else {
            return candidates[0].model.id
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = idTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            return candidates[0].model.id
        }
        enc.setDepthStencilState(depthState)
        enc.setRenderPipelineState(pickPipeline)
        let pickAspect = Float(pickW) / Float(max(1, pickH))
        let viewProj = camera.viewProjection(aspect: pickAspect, nearZ: 0.05, farZ: 150.0)
        for (idx, model) in hitModels.enumerated() {
            let objID = idx + 1
            let r = Float(objID & 0xFF) / 255.0
            let g = Float((objID >> 8) & 0xFF) / 255.0
            model.encodeForPicking(into: enc, viewProj: viewProj, idColor: SIMD4<Float>(r, g, 0, 1))
        }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        if cmd.status == .completed {
            let cx = min(max(Int((point.x * Double(pickW)).rounded(.down)), 0), pickW - 1)
            let cy = min(max(Int((point.y * Double(pickH)).rounded(.down)), 0), pickH - 1)
            let radius = 4
            let x0 = max(0, cx - radius)
            let y0 = max(0, cy - radius)
            let x1 = min(pickW - 1, cx + radius)
            let y1 = min(pickH - 1, cy + radius)
            let rw = x1 - x0 + 1
            let rh = y1 - y0 + 1
            var pixels = [UInt8](repeating: 0, count: rw * rh * 4)
            idTex.getBytes(
                &pixels,
                bytesPerRow: rw * 4,
                from: MTLRegionMake2D(x0, y0, rw, rh),
                mipmapLevel: 0
            )

            var bestID = 0
            var bestDistSq = Int.max
            for py in 0..<rh {
                let dy = (y0 + py) - cy
                for px in 0..<rw {
                    let dx = (x0 + px) - cx
                    let d2 = dx * dx + dy * dy
                    if d2 >= bestDistSq { continue }
                    let off = (py * rw + px) * 4
                    let objID = Int(pixels[off]) | (Int(pixels[off + 1]) << 8)
                    if objID > 0 && objID <= hitModels.count {
                        bestDistSq = d2
                        bestID = objID
                        if d2 == 0 { return hitModels[objID - 1].id }
                    }
                }
            }
            if bestID > 0 { return hitModels[bestID - 1].id }
        }
        return candidates[0].model.id
    }

    private func appendHelperWireframe(
        _ helper: Stage3DSceneHelper,
        selected: Bool,
        primary: Bool,
        accentColor: SIMD4<Float>,
        into out: inout [LineVertex]
    ) {
        func seg(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD4<Float>) {
            out.append(LineVertex(pos: SIMD4(a.x, a.y, a.z, 1), color: c))
            out.append(LineVertex(pos: SIMD4(b.x, b.y, b.z, 1), color: c))
        }
        func ring(center: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>, radius: Float, steps: Int, color: SIMD4<Float>) {
            var prev = center + u * radius
            for s in 1...steps {
                let a = Float(s) / Float(steps) * .pi * 2.0
                let cur = center + (u * cos(a) + v * sin(a)) * radius
                seg(prev, cur, color)
                prev = cur
            }
        }

        switch helper.kind {
        case .camera(let cam):
            let baseCol = selected
                ? (primary ? accentColor : SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.78))
                : SIMD4<Float>(0.34, 0.84, 0.98, 0.92)
            let aimCol = SIMD4<Float>(baseCol.x, baseCol.y, baseCol.z, selected ? 0.55 : 0.28)
            let eye = cam.eyePosition
            let tgt = cam.target
            let rawDir = tgt - eye
            let fwd = simd_length_squared(rawDir) > 1e-8 ? simd_normalize(rawDir) : SIMD3<Float>(0, 0, -1)
            let baseUp: SIMD3<Float> = abs(simd_dot(fwd, SIMD3<Float>(0, 1, 0))) > 0.995
                ? SIMD3<Float>(0, 0, -1)
                : SIMD3<Float>(0, 1, 0)
            var up = simd_normalize(baseUp - fwd * simd_dot(baseUp, fwd))
            if abs(cam.rollDegrees) > 0.001 {
                let rad = cam.rollDegrees * .pi / 180.0
                let c = cos(rad), s = sin(rad)
                up = simd_normalize(up * c + simd_cross(fwd, up) * s + fwd * simd_dot(fwd, up) * (1 - c))
            }
            let right = simd_normalize(simd_cross(fwd, up))

            // Camera body box behind the eye
            let bw: Float = 0.16, bh: Float = 0.11, bd: Float = 0.22
            let c0 = eye - right * bw - up * bh
            let c1 = eye + right * bw - up * bh
            let c2 = eye + right * bw + up * bh
            let c3 = eye - right * bw + up * bh
            let b0 = c0 - fwd * bd, b1 = c1 - fwd * bd, b2 = c2 - fwd * bd, b3 = c3 - fwd * bd
            seg(c0, c1, baseCol); seg(c1, c2, baseCol); seg(c2, c3, baseCol); seg(c3, c0, baseCol)
            seg(b0, b1, baseCol); seg(b1, b2, baseCol); seg(b2, b3, baseCol); seg(b3, b0, baseCol)
            seg(c0, b0, baseCol); seg(c1, b1, baseCol); seg(c2, b2, baseCol); seg(c3, b3, baseCol)

            // Oriented lens frustum pyramid (reflects FOV or Ortho scale)
            let frustumDepth: Float = 0.65
            let halfH: Float
            if cam.projection == .perspective {
                halfH = min(max(tan(cam.fov * 0.5 * .pi / 180.0) * frustumDepth, 0.12), 0.95)
            } else {
                halfH = min(max(cam.orthoScale * 0.12, 0.18), 0.85)
            }
            let halfW = halfH * (16.0 / 9.0)
            let fCenter = eye + fwd * frustumDepth
            let f0 = fCenter - right * halfW - up * halfH
            let f1 = fCenter + right * halfW - up * halfH
            let f2 = fCenter + right * halfW + up * halfH
            let f3 = fCenter - right * halfW + up * halfH
            seg(eye, f0, baseCol); seg(eye, f1, baseCol); seg(eye, f2, baseCol); seg(eye, f3, baseCol)
            seg(f0, f1, baseCol); seg(f1, f2, baseCol); seg(f2, f3, baseCol); seg(f3, f0, baseCol)

            // Top-up indicator triangle (clearly shows camera up / roll)
            let uLeft = fCenter - right * (halfW * 0.35) + up * (halfH + 0.04)
            let uRight = fCenter + right * (halfW * 0.35) + up * (halfH + 0.04)
            let uTip = fCenter + up * (halfH + 0.22)
            seg(uLeft, uRight, baseCol); seg(uRight, uTip, baseCol); seg(uTip, uLeft, baseCol)

            // Aim line to look-at target
            seg(fCenter, tgt, aimCol)

        case .light(let light):
            let lCol = SIMD4<Float>(
                max(0.35, light.color.x),
                max(0.35, light.color.y),
                max(0.35, light.color.z),
                light.enabled ? 0.95 : 0.35
            )
            let baseCol = selected
                ? (primary ? accentColor : SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.80))
                : lCol
            let aimCol = SIMD4<Float>(baseCol.x, baseCol.y, baseCol.z, selected ? 0.58 : 0.32)
            let pos = light.position
            let tgt = light.target
            let rawDir = tgt - pos
            let fwd = simd_length_squared(rawDir) > 1e-8 ? simd_normalize(rawDir) : SIMD3<Float>(0, -1, 0)
            let (u, v) = Self.orthonormalPlane(for: fwd)

            switch light.kind {
            case .directional:
                // Sun diamond + 3 parallel aim beams
                let r: Float = 0.22
                let top = pos + SIMD3<Float>(0, r, 0), bot = pos - SIMD3<Float>(0, r, 0)
                let px = pos + SIMD3<Float>(r, 0, 0), nx = pos - SIMD3<Float>(r, 0, 0)
                let pz = pos + SIMD3<Float>(0, 0, r), nz = pos - SIMD3<Float>(0, 0, r)
                for p in [px, nx, pz, nz] { seg(top, p, baseCol); seg(bot, p, baseCol) }
                seg(px, pz, baseCol); seg(pz, nx, baseCol); seg(nx, nz, baseCol); seg(nz, px, baseCol)
                let rayLen: Float = 1.05
                for offset in [SIMD3<Float>.zero, u * 0.18, -u * 0.18, v * 0.18, -v * 0.18] {
                    seg(pos + offset, pos + offset + fwd * rayLen, baseCol)
                }
                seg(pos, tgt, aimCol)

            case .point:
                // 3 orthogonal bulb rings + subtle radius preview when selected
                let r: Float = 0.24
                ring(center: pos, u: SIMD3(1, 0, 0), v: SIMD3(0, 1, 0), radius: r, steps: 20, color: baseCol)
                ring(center: pos, u: SIMD3(1, 0, 0), v: SIMD3(0, 0, 1), radius: r, steps: 20, color: baseCol)
                ring(center: pos, u: SIMD3(0, 1, 0), v: SIMD3(0, 0, 1), radius: r, steps: 20, color: baseCol)
                let ray: Float = 0.36
                seg(pos - SIMD3(ray, 0, 0), pos + SIMD3(ray, 0, 0), baseCol)
                seg(pos - SIMD3(0, ray, 0), pos + SIMD3(0, ray, 0), baseCol)
                seg(pos - SIMD3(0, 0, ray), pos + SIMD3(0, 0, ray), baseCol)
                if selected {
                    let previewR = min(max(light.radius * 0.15, 0.45), 3.5)
                    ring(center: pos, u: SIMD3(1, 0, 0), v: SIMD3(0, 0, 1), radius: previewR, steps: 32, color: aimCol)
                }

            case .spot:
                // Spotlight cone matching angleOuter + inner ring + aim line
                let coneLen: Float = 1.15
                let outerR = min(max(tan(light.angleOuter * .pi / 180.0) * coneLen, 0.12), 1.8)
                let innerR = min(max(tan(light.angleInner * .pi / 180.0) * coneLen, 0.06), outerR * 0.95)
                let baseCenter = pos + fwd * coneLen
                ring(center: baseCenter, u: u, v: v, radius: outerR, steps: 28, color: baseCol)
                ring(center: baseCenter, u: u, v: v, radius: innerR, steps: 20, color: aimCol)
                for dir in [u, -u, v, -v] {
                    seg(pos, baseCenter + dir * outerR, baseCol)
                }
                seg(pos, tgt, aimCol)
            }
        }
    }

    private func ensurePickTargets(width: Int, height: Int) -> (MTLTexture, MTLTexture)? {
        if let c = pickColorTarget, let d = pickDepthTarget, c.width == width, c.height == height {
            return (c, d)
        }
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        cd.usage = [.renderTarget, .shaderRead]
        cd.storageMode = .shared
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        dd.usage = [.renderTarget]
        dd.storageMode = .private
        guard let c = context.device.makeTexture(descriptor: cd),
              let d = context.device.makeTexture(descriptor: dd) else { return nil }
        pickColorTarget = c
        pickDepthTarget = d
        return (c, d)
    }

    private func ensureTargets() -> MTLTexture? {
        if let colorTarget, depthTarget != nil { return colorTarget }
        guard let color = try? context.makeTarget(width: renderSize.width, height: renderSize.height) else { return nil }
        let dd = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: renderSize.width,
            height: renderSize.height,
            mipmapped: false
        )
        dd.usage = [.renderTarget]
        dd.storageMode = .private
        guard let depth = context.device.makeTexture(descriptor: dd) else { return nil }
        self.colorTarget = color
        self.depthTarget = depth
        return color
    }

    private static let lineMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct StageLineIn {
        float4 pos;
        float4 color;
    };
    struct StageLineOut {
        float4 pos [[position]];
        float4 color;
    };

    vertex StageLineOut stageLineVS(
        uint vid [[vertex_id]],
        const device StageLineIn* verts [[buffer(0)]],
        constant float4x4& viewProj [[buffer(1)]]
    ) {
        StageLineOut o;
        o.pos = viewProj * float4(verts[vid].pos.xyz, 1.0);
        o.color = verts[vid].color;
        return o;
    }

    fragment float4 stageLineFS(StageLineOut i [[stage_in]]) {
        return i.color;
    }

    struct StagePickVertexIn {
        float4 position;
        float4 normal;
        float2 uv;
        float2 pad;
        float4 color;
    };
    struct StagePickUniforms {
        float4x4 viewProj;
        float4x4 modelMatrix;
        float4 idColor;
    };
    struct StagePickOut {
        float4 pos [[position]];
    };

    struct StageGPUInstanceData {
        float4x4 transform;
        float4 tintAndScale;
        float4 mapUV;
    };

    vertex StagePickOut stagePickVS(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device StagePickVertexIn* verts [[buffer(0)]],
        constant StagePickUniforms& u [[buffer(1)]],
        const device StageGPUInstanceData* instances [[buffer(2)]]
    ) {
        StagePickOut o;
        float3 localP = verts[vid].position.xyz * instances[iid].tintAndScale.w;
        float4 world = u.modelMatrix * (instances[iid].transform * float4(localP, 1.0));
        o.pos = u.viewProj * world;
        return o;
    }

    fragment float4 stagePickFS(constant StagePickUniforms& u [[buffer(0)]]) {
        return u.idColor;
    }
    """
}
