import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Snapshot of a `Camera3DNode` consumed by `Render3DNode` and `SatinStageRenderer`.
public struct Camera3DDescriptor: Sendable, Equatable {
    public enum Mode: String, CaseIterable, Sendable {
        case orbit = "Orbit"
        case free = "Free"
        case splinePath = "Spline Path"
    }

    public enum PathPreset: String, CaseIterable, Sendable {
        case figure8 = "Figure-8"
        case craneSweep = "Crane Sweep"
        case flyThrough = "Fly-Through"
        case dollyOrbit = "Dolly Orbit"
        case custom = "Custom 4-Point"
    }

    public enum PathLoop: String, CaseIterable, Sendable {
        case loop = "Loop"
        case pingPong = "Ping-Pong"
        case once = "Once"
    }

    public enum Projection: String, CaseIterable, Sendable {
        case perspective = "Perspective"
        case orthographic = "Orthographic"
    }

    public var id: NodeID
    public var mode: Mode
    public var projection: Projection
    public var eyePosition: SIMD3<Float>
    public var target: SIMD3<Float>
    public var fov: Float
    public var orthoScale: Float
    public var near: Float
    public var far: Float
    public var rollDegrees: Float
    public var autoFocus: Bool
    public var focusDistance: Float
    public var revision: UInt64

    public init(
        id: NodeID,
        mode: Mode,
        projection: Projection,
        eyePosition: SIMD3<Float>,
        target: SIMD3<Float>,
        fov: Float,
        orthoScale: Float,
        near: Float,
        far: Float,
        rollDegrees: Float,
        autoFocus: Bool,
        focusDistance: Float,
        revision: UInt64
    ) {
        self.id = id
        self.mode = mode
        self.projection = projection
        self.eyePosition = eyePosition
        self.target = target
        self.fov = fov
        self.orthoScale = orthoScale
        self.near = near
        self.far = far
        self.rollDegrees = rollDegrees
        self.autoFocus = autoFocus
        self.focusDistance = focusDistance
        self.revision = revision
    }

    /// Resolved DoF focus distance (either auto-measured eye-to-target distance or manual focus distance).
    public var resolvedFocusDistance: Float {
        if autoFocus {
            return max(0.05, simd_length(eyePosition - target))
        }
        return max(0.05, focusDistance)
    }
}

/// Spatial **Camera 3D** node (`cam3d`) providing Perspective or Orthographic virtual cameras
/// in Orbit or Free-position mode with Roll, Near/Far clip, Turntable animation, and Focus controls.
/// Wire `cam` into any `Render 3D` node's `camera` input socket — or select it by name in `Render 3D`'s Inspector
/// to drive multiple live camera angles simultaneously for show switching.
@MainActor
public final class Camera3DNode: CanvasNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["target"]

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string(Camera3DDescriptor.Mode.orbit.rawValue),
        "projection": .string(Camera3DDescriptor.Projection.perspective.rawValue),
        "target": .string("Manual"),
        "yaw": .float(28.0),
        "pitch": .float(18.0),
        "distance": .float(3.4),
        "pos_x": .float(2.4),
        "pos_y": .float(1.6),
        "pos_z": .float(3.0),
        "target_x": .float(0.0),
        "target_y": .float(0.0),
        "target_z": .float(0.0),
        "fov": .float(45.0),
        "ortho_scale": .float(4.0),
        "roll": .float(0.0),
        "near": .float(0.05),
        "far": .float(180.0),
        "turntable": .bool(false),
        "turntable_speed": .float(20.0),
        "path_preset": .string(Camera3DDescriptor.PathPreset.figure8.rawValue),
        "path_progress": .float(0.0),
        "path_auto": .bool(false),
        "path_speed": .float(0.15),
        "path_loop": .string(Camera3DDescriptor.PathLoop.loop.rawValue),
        "path_radius": .float(3.6),
        "path_height": .float(1.4),
        "path_look_ahead": .bool(false),
        "p0_x": .float(-3.0), "p0_y": .float(1.2), "p0_z": .float(3.0),
        "p1_x": .float(3.0),  "p1_y": .float(2.4), "p1_z": .float(2.2),
        "p2_x": .float(2.5),  "p2_y": .float(0.8), "p2_z": .float(-3.0),
        "p3_x": .float(-2.8), "p3_y": .float(2.0), "p3_z": .float(-2.2),
        "auto_focus": .bool(true),
        "focus_distance": .float(3.4),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var cameraRevision: UInt64 = 1

    private let context: RenderContext
    private var dirty = true
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var engineClockDelta: Double?

    // Parameters
    private var mode: Camera3DDescriptor.Mode = .orbit
    private var projection: Camera3DDescriptor.Projection = .perspective
    private var yaw: Double = 28.0
    private var pitch: Double = 18.0
    private var distance: Double = 3.4
    private var posX: Double = 2.4
    private var posY: Double = 1.6
    private var posZ: Double = 3.0
    private var targetX: Double = 0.0
    private var targetY: Double = 0.0
    private var targetZ: Double = 0.0
    private var fov: Double = 45.0
    private var orthoScale: Double = 4.0
    private var roll: Double = 0.0
    private var near: Double = 0.05
    private var far: Double = 180.0
    private var turntable: Bool = false
    private var turntableSpeed: Double = 20.0
    private var pathPreset: Camera3DDescriptor.PathPreset = .figure8
    private var pathProgress: Double = 0.0
    private var pathAuto: Bool = false
    private var pathSpeed: Double = 0.15
    private var pathLoop: Camera3DDescriptor.PathLoop = .loop
    private var pathDirection: Double = 1.0
    private var pathRadius: Double = 3.6
    private var pathHeight: Double = 1.4
    private var pathLookAhead: Bool = false
    private var p0: SIMD3<Float> = SIMD3(-3.0, 1.2, 3.0)
    private var p1: SIMD3<Float> = SIMD3(3.0, 2.4, 2.2)
    private var p2: SIMD3<Float> = SIMD3(2.5, 0.8, -3.0)
    private var p3: SIMD3<Float> = SIMD3(-2.8, 2.0, -2.2)
    private var autoFocus: Bool = true
    private var focusDistance: Double = 3.4

    // Look-at target tracking (wired `target` port overrides Inspector `target` dropdown)
    private var selectedTargetName: String = "Manual"
    private var availableTargetNames: [String] = []
    private var wiredTarget: (name: String, position: SIMD3<Float>)?
    private var sceneTargets: [(name: String, position: SIMD3<Float>)] = []
    private var lastResolvedTargetName: String = "Manual"
    private var lastResolvedTargetPos: SIMD3<Float> = .zero

    private struct ViewfinderUniforms {
        var params: SIMD4<Float>   // x=modeIdx, y=projIdx, z=fovNorm, w=rollRad
        var accent: SIMD4<Float>   // rgb + turntableActive
    }

    private lazy var previewPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.previewMetalSource, options: nil),
              let vs = lib.makeFunction(name: "camPrevVS"),
              let fs = lib.makeFunction(name: "camPrevFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 512, height: 288)
        updateBadge()
    }

    public var needsRender: Bool {
        dirty || isTurntableActive
    }

    /// Updates the live 3D look-at target context (wired `.geometry` input takes precedence over Inspector `target` dropdown).
    public func setTargetContext(
        wired: (name: String, position: SIMD3<Float>)?,
        available: [(name: String, position: SIMD3<Float>)]
    ) {
        wiredTarget = wired
        sceneTargets = available
        let names = available.map(\.name)
        if names != availableTargetNames {
            availableTargetNames = names
        }
        let resolved = resolvedExternalTarget()
        let nextName = resolved?.name ?? "Manual"
        let nextPos = resolved?.position ?? SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
        if nextName != lastResolvedTargetName || simd_length_squared(nextPos - lastResolvedTargetPos) > 1e-8 {
            lastResolvedTargetName = nextName
            lastResolvedTargetPos = nextPos
            cameraRevision &+= 1
            dirty = true
            updateBadge()
        }
    }

    private func resolvedExternalTarget() -> (name: String, position: SIMD3<Float>)? {
        if let wiredTarget { return wiredTarget }
        guard selectedTargetName != "Manual" else { return nil }
        return sceneTargets.first { $0.name.caseInsensitiveCompare(selectedTargetName) == .orderedSame }
    }

    /// World-space eye position used by 3D Stage gizmos, picking, and framing.
    public var worldPosition: SIMD3<Float> { descriptor.eyePosition }

    /// Moves the camera rig cleanly in world space. When locked to a 3D target object, keeps aiming at that target.
    public func translateBy(_ delta: SIMD3<Float>) {
        guard simd_length_squared(delta) > 1e-12 else { return }
        if let ext = resolvedExternalTarget() {
            if mode == .free {
                posX += Double(delta.x)
                posY += Double(delta.y)
                posZ += Double(delta.z)
            } else {
                let newEye = descriptor.eyePosition + delta
                let offset = newEye - ext.position
                let dist = max(0.2, simd_length(offset))
                distance = Double(dist)
                yaw = Double(atan2(offset.x, offset.z)) * 180.0 / .pi
                pitch = Double(asin(min(max(offset.y / dist, -0.999), 0.999))) * 180.0 / .pi
            }
        } else {
            targetX += Double(delta.x)
            targetY += Double(delta.y)
            targetZ += Double(delta.z)
            if mode == .free {
                posX += Double(delta.x)
                posY += Double(delta.y)
                posZ += Double(delta.z)
            }
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    /// Rotates the camera orientation in degrees (`deg.x` pitch, `deg.y` yaw, `deg.z` roll).
    public func rotateBy(deltaDegrees deg: SIMD3<Float>) {
        guard simd_length_squared(deg) > 1e-10 else { return }
        if mode == .orbit {
            yaw += Double(deg.y)
            pitch = min(max(pitch + Double(deg.x), -89.0), 89.0)
            roll += Double(deg.z)
        } else {
            let eye = SIMD3<Float>(Float(posX), Float(posY), Float(posZ))
            let tgt = SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
            var dir = tgt - eye
            let rawLen = simd_length(dir)
            let len = max(0.1, rawLen)
            dir = rawLen > 1e-5 ? (dir / rawLen) : SIMD3<Float>(0, 0, -1)
            if abs(deg.y) > 1e-5 {
                let rad = deg.y * .pi / 180.0
                let qY = simd_quatf(angle: rad, axis: SIMD3<Float>(0, 1, 0))
                dir = qY.act(dir)
            }
            if abs(deg.x) > 1e-5 {
                let up = abs(dir.y) > 0.99 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
                let right = simd_normalize(simd_cross(dir, up))
                let rad = deg.x * .pi / 180.0
                let qX = simd_quatf(angle: rad, axis: right)
                let candidate = qX.act(dir)
                if abs(candidate.y) < 0.995 { dir = candidate }
            }
            let newTgt = eye + simd_normalize(dir) * len
            targetX = Double(newTgt.x)
            targetY = Double(newTgt.y)
            targetZ = Double(newTgt.z)
            roll += Double(deg.z)
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    /// Scales camera lens frustum (`fov` in Perspective, `ortho_scale` in Orthographic).
    public func scaleUniformlyBy(factor: Double) {
        guard factor.isFinite, factor > 0.001 else { return }
        if projection == .perspective {
            fov = min(max(fov * factor, 10.0), 120.0)
        } else {
            orthoScale = min(max(orthoScale * factor, 0.2), 60.0)
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    public func scaleAxis(_ axis: Int, factor: Double) {
        scaleUniformlyBy(factor: factor)
    }

    /// Interactive viewport orbit when looking directly through this Camera 3D in the 3D Stage.
    public func orbitBy(deltaYaw: Double, deltaPitch: Double) {
        if mode == .orbit {
            yaw = (yaw + deltaYaw).truncatingRemainder(dividingBy: 360)
            pitch = min(max(pitch + deltaPitch, -89.0), 89.0)
        } else {
            let tgt = SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
            let offset = SIMD3<Float>(Float(posX), Float(posY), Float(posZ)) - tgt
            let dist = max(0.2, simd_length(offset))
            var curYaw = Double(atan2(offset.x, offset.z)) * 180.0 / .pi
            var curPitch = Double(asin(min(max(offset.y / dist, -0.999), 0.999))) * 180.0 / .pi
            curYaw = (curYaw + deltaYaw).truncatingRemainder(dividingBy: 360)
            curPitch = min(max(curPitch + deltaPitch, -89.0), 89.0)
            let yr = Float(curYaw * .pi / 180.0)
            let pr = Float(curPitch * .pi / 180.0)
            let newEye = tgt + SIMD3<Float>(dist * cos(pr) * sin(yr), dist * sin(pr), dist * cos(pr) * cos(yr))
            posX = Double(newEye.x)
            posY = Double(newEye.y)
            posZ = Double(newEye.z)
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    /// Interactive viewport pan when looking directly through this Camera 3D in the 3D Stage.
    public func panBy(deltaX: Double, deltaY: Double) {
        let eye = descriptor.eyePosition
        let tgt = descriptor.target
        let dist = max(0.2, simd_length(eye - tgt))
        let f = simd_normalize(tgt - eye)
        let upHint: SIMD3<Float> = abs(f.y) > 0.995 ? SIMD3(0, 0, -1) : SIMD3(0, 1, 0)
        let r = simd_normalize(simd_cross(f, upHint))
        let u = simd_cross(r, f)
        let scale = dist * 0.0022
        let delta = (-r * Float(deltaX) + u * Float(deltaY)) * scale
        translateBy(delta)
    }

    /// Interactive viewport zoom when looking directly through this Camera 3D in the 3D Stage.
    public func zoomBy(delta: Double) {
        if projection == .orthographic {
            orthoScale = min(max(orthoScale * (1.0 + delta), 0.2), 60.0)
        } else if mode == .orbit {
            distance = min(max(distance * (1.0 + delta), 0.25), 80.0)
        } else {
            let tgt = SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
            let eye = SIMD3<Float>(Float(posX), Float(posY), Float(posZ))
            let offset = eye - tgt
            let dist = max(0.25, simd_length(offset))
            let nextDist = min(max(dist * Float(1.0 + delta), 0.25), 80.0)
            let newEye = tgt + simd_normalize(offset) * nextDist
            posX = Double(newEye.x)
            posY = Double(newEye.y)
            posZ = Double(newEye.z)
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    private static func catmullRom(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>, t: Float) -> SIMD3<Float> {
        let t2 = t * t
        let t3 = t2 * t
        let c0: SIMD3<Float> = 2.0 * p1
        let c1: SIMD3<Float> = (p2 - p0) * t
        let c2: SIMD3<Float> = (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
        let c3: SIMD3<Float> = (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3
        return 0.5 * (c0 + c1 + c2 + c3)
    }

    private func evaluateSplinePosition(at uRaw: Double, center: SIMD3<Float>) -> SIMD3<Float> {
        let u = (uRaw >= 0.0 && uRaw <= 1.0) ? uRaw : (uRaw - floor(uRaw))
        let r = Float(max(0.25, pathRadius))
        let h = Float(pathHeight)
        let twoPi = Float.pi * 2.0
        let a = Float(u) * twoPi
        switch pathPreset {
        case .figure8:
            return center + SIMD3<Float>(sin(a) * r, h + sin(a * 2.0) * (h * 0.45), sin(a) * cos(a) * r * 1.4)
        case .craneSweep:
            let s = Float(u) * Float.pi
            return center + SIMD3<Float>(cos(s) * r, h * 0.35 + sin(s) * h * 1.45, sin(s) * r * 0.85 + 0.4)
        case .flyThrough:
            let pts: [SIMD3<Float>] = [
                center + SIMD3(-r, h * 0.5, r * 1.2),
                center + SIMD3(-r * 0.35, h * 0.25, r * 0.35),
                center + SIMD3(r * 0.4, h * 0.9, -r * 0.4),
                center + SIMD3(r, h * 0.6, -r * 1.2),
            ]
            return evaluateClosedCatmullRom(pts, u: Float(u))
        case .dollyOrbit:
            let dist = r * (0.72 + 0.38 * cos(a * 2.0))
            return center + SIMD3<Float>(sin(a) * dist, h * (0.65 + 0.35 * sin(a)), cos(a) * dist)
        case .custom:
            return evaluateClosedCatmullRom([p0, p1, p2, p3], u: Float(u))
        }
    }

    private func evaluateClosedCatmullRom(_ pts: [SIMD3<Float>], u: Float) -> SIMD3<Float> {
        let n = pts.count
        guard n >= 4 else { return pts.first ?? .zero }
        let scaled = u * Float(n)
        let seg = Int(floor(scaled)) % n
        let localT = scaled - floor(scaled)
        let i0 = (seg - 1 + n) % n
        let i1 = seg % n
        let i2 = (seg + 1) % n
        let i3 = (seg + 2) % n
        return Self.catmullRom(pts[i0], pts[i1], pts[i2], pts[i3], t: localT)
    }

    public var descriptor: Camera3DDescriptor {
        let baseTarget = resolvedExternalTarget()?.position ?? SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
        let eye: SIMD3<Float>
        var target = baseTarget
        switch mode {
        case .orbit:
            let yRad = Float(yaw * .pi / 180.0)
            let pRad = Float(min(max(pitch, -89.0), 89.0) * .pi / 180.0)
            let dist = Float(max(0.1, distance))
            let cp = cos(pRad)
            eye = baseTarget + SIMD3<Float>(dist * cp * sin(yRad), dist * sin(pRad), dist * cp * cos(yRad))
        case .free:
            eye = SIMD3<Float>(Float(posX), Float(posY), Float(posZ))
        case .splinePath:
            eye = evaluateSplinePosition(at: pathProgress, center: baseTarget)
            if pathLookAhead {
                let ahead = evaluateSplinePosition(at: pathProgress + 0.015, center: baseTarget)
                if simd_length_squared(ahead - eye) > 1e-6 {
                    target = ahead
                }
            }
        }
        return Camera3DDescriptor(
            id: id,
            mode: mode,
            projection: projection,
            eyePosition: eye,
            target: target,
            fov: Float(min(max(fov, 10), 120)),
            orthoScale: Float(max(0.1, orthoScale)),
            near: Float(max(0.005, near)),
            far: Float(max(near + 1.0, far)),
            rollDegrees: Float(roll),
            autoFocus: autoFocus,
            focusDistance: Float(max(0.05, focusDistance)),
            revision: cameraRevision
        )
    }

    public var paramSpecs: [ParamSpec] {
        var targetChoices = ["Manual"] + availableTargetNames
        if selectedTargetName != "Manual", !targetChoices.contains(selectedTargetName) {
            targetChoices.append(selectedTargetName)
        }
        var specs: [ParamSpec] = [
            ParamSpec("mode", .choice(Camera3DDescriptor.Mode.allCases.map(\.rawValue)), "Orbit around target or Free world-space position", group: "Camera"),
            ParamSpec("projection", .choice(Camera3DDescriptor.Projection.allCases.map(\.rawValue)), "Perspective lens or Orthographic projection", group: "Lens"),
            ParamSpec("target", .choice(targetChoices), "3D object to aim at (wiring a 3D node's geo output to target overrides this)", group: "Transform"),
        ]
        if mode == .orbit {
            specs += [
                ParamSpec("yaw", .number(-360...360), "Orbit yaw angle (degrees)", group: "Transform", step: 0.5, unbounded: true),
                ParamSpec("pitch", .number(-89...89), "Orbit pitch elevation (degrees)", group: "Transform", step: 0.5),
                ParamSpec("distance", .number(0.2...80), "Orbit distance from target", group: "Transform", step: 0.05, unbounded: true),
                ParamSpec("turntable", .bool, "Continuously orbit camera", group: "Camera"),
                ParamSpec("turntable_speed", .number(-180...180), "Turntable orbit speed (deg/s)", group: "Camera", step: 1.0),
            ]
        } else if mode == .splinePath {
            specs += [
                ParamSpec("path_preset", .choice(Camera3DDescriptor.PathPreset.allCases.map(\.rawValue)), "3D Catmull-Rom camera trajectory preset", group: "Spline Path"),
                ParamSpec("path_progress", .number(0...1), "Normalized position along spline (0–1); uncheck Auto to scrub and hold in place", group: "Spline Path", step: 0.005),
                ParamSpec("path_auto", .bool, "Auto-advance camera along spline path (uncheck to position manually with Path Progress)", group: "Spline Path"),
            ]
            if pathAuto {
                specs += [
                    ParamSpec("path_speed", .number(-2.0...2.0), "Spline traversal speed (cycles/sec)", group: "Spline Path", step: 0.01),
                    ParamSpec("path_loop", .choice(Camera3DDescriptor.PathLoop.allCases.map(\.rawValue)), "Spline playback mode: Loop, Ping-Pong, or Once", group: "Spline Path"),
                ]
            }
            specs += [
                ParamSpec("path_radius", .number(0.3...40.0), "Spline path horizontal radius", group: "Spline Path", step: 0.05),
                ParamSpec("path_height", .number(-10.0...20.0), "Spline path vertical elevation", group: "Spline Path", step: 0.05),
                ParamSpec("path_look_ahead", .bool, "Aim camera forward along path tangent instead of at target", group: "Spline Path"),
            ]
            if pathPreset == .custom {
                specs += [
                    ParamSpec("p0_x", .number(-30...30), "Waypoint 0 X", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p0_y", .number(-30...30), "Waypoint 0 Y", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p0_z", .number(-30...30), "Waypoint 0 Z", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p1_x", .number(-30...30), "Waypoint 1 X", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p1_y", .number(-30...30), "Waypoint 1 Y", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p1_z", .number(-30...30), "Waypoint 1 Z", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p2_x", .number(-30...30), "Waypoint 2 X", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p2_y", .number(-30...30), "Waypoint 2 Y", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p2_z", .number(-30...30), "Waypoint 2 Z", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p3_x", .number(-30...30), "Waypoint 3 X", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p3_y", .number(-30...30), "Waypoint 3 Y", group: "Waypoints", step: 0.1, unbounded: true),
                    ParamSpec("p3_z", .number(-30...30), "Waypoint 3 Z", group: "Waypoints", step: 0.1, unbounded: true),
                ]
            }
        } else {
            specs += [
                ParamSpec("pos_x", .number(-30...30), "Camera world X position", group: "Transform", step: 0.05, unbounded: true),
                ParamSpec("pos_y", .number(-30...30), "Camera world Y position", group: "Transform", step: 0.05, unbounded: true),
                ParamSpec("pos_z", .number(-30...30), "Camera world Z position", group: "Transform", step: 0.05, unbounded: true),
            ]
        }
        if resolvedExternalTarget() == nil {
            specs += [
                ParamSpec("target_x", .number(-30...30), "Look-at target X", group: "Transform", step: 0.05, unbounded: true),
                ParamSpec("target_y", .number(-30...30), "Look-at target Y", group: "Transform", step: 0.05, unbounded: true),
                ParamSpec("target_z", .number(-30...30), "Look-at target Z", group: "Transform", step: 0.05, unbounded: true),
            ]
        }
        if projection == .perspective {
            specs.append(ParamSpec("fov", .number(10...120), "Vertical field of view (degrees)", group: "Lens", step: 0.5))
        } else {
            specs.append(ParamSpec("ortho_scale", .number(0.5...40), "Orthographic view height in world units", group: "Lens", step: 0.1, unbounded: true))
        }
        specs += [
            ParamSpec("roll", .number(-180...180), "Camera roll / Dutch tilt (degrees)", group: "Lens", step: 0.5, unbounded: true),
            ParamSpec("near", .number(0.01...10), "Near clip plane distance", group: "Lens", step: 0.01),
            ParamSpec("far", .number(5...500), "Far clip plane distance", group: "Lens", step: 1.0, unbounded: true),
            ParamSpec("auto_focus", .bool, "Auto-focus depth of field on look-at target", group: "Focus"),
            ParamSpec("focus_distance", .number(0.1...60), "Manual DoF focus distance", group: "Focus", step: 0.05, unbounded: true),
        ]
        return specs
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(mode.rawValue)
        case "projection": .string(projection.rawValue)
        case "target": .string(wiredTarget?.name ?? selectedTargetName)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "pos_z": .float(posZ)
        case "target_x": .float(targetX)
        case "target_y": .float(targetY)
        case "target_z": .float(targetZ)
        case "fov": .float(fov)
        case "ortho_scale": .float(orthoScale)
        case "roll": .float(roll)
        case "near": .float(near)
        case "far": .float(far)
        case "turntable": .bool(turntable)
        case "turntable_speed": .float(turntableSpeed)
        case "path_preset": .string(pathPreset.rawValue)
        case "path_progress": .float(pathProgress)
        case "path_auto", "path_play": .bool(pathAuto)
        case "path_speed": .float(pathSpeed)
        case "path_loop": .string(pathLoop.rawValue)
        case "path_radius": .float(pathRadius)
        case "path_height": .float(pathHeight)
        case "path_look_ahead": .bool(pathLookAhead)
        case "p0_x": .float(Double(p0.x))
        case "p0_y": .float(Double(p0.y))
        case "p0_z": .float(Double(p0.z))
        case "p1_x": .float(Double(p1.x))
        case "p1_y": .float(Double(p1.y))
        case "p1_z": .float(Double(p1.z))
        case "p2_x": .float(Double(p2.x))
        case "p2_y": .float(Double(p2.y))
        case "p2_z": .float(Double(p2.z))
        case "p3_x": .float(Double(p3.x))
        case "p3_y": .float(Double(p3.y))
        case "p3_z": .float(Double(p3.z))
        case "auto_focus": .bool(autoFocus)
        case "focus_distance": .float(focusDistance)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)):
            if let m = Camera3DDescriptor.Mode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                mode = m
            }
        case ("projection", .string(let s)):
            if let p = Camera3DDescriptor.Projection.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                projection = p
            }
        case ("target", .string(let s)):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            selectedTargetName = trimmed.isEmpty ? "Manual" : trimmed
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = max(0.2, v)
        case ("pos_x", .float(let v)): posX = v
        case ("pos_y", .float(let v)): posY = v
        case ("pos_z", .float(let v)): posZ = v
        case ("target_x", .float(let v)): targetX = v
        case ("target_y", .float(let v)): targetY = v
        case ("target_z", .float(let v)): targetZ = v
        case ("fov", .float(let v)): fov = min(max(v, 10), 120)
        case ("ortho_scale", .float(let v)): orthoScale = max(0.1, v)
        case ("roll", .float(let v)): roll = v
        case ("near", .float(let v)): near = min(max(v, 0.005), 50)
        case ("far", .float(let v)): far = max(1.0, v)
        case ("turntable", .bool(let b)): turntable = b
        case ("turntable_speed", .float(let v)): turntableSpeed = v
        case ("path_preset", .string(let s)):
            if let p = Camera3DDescriptor.PathPreset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { pathPreset = p }
        case ("path_progress", .float(let v)): pathProgress = min(max(v, 0.0), 1.0)
        case ("path_auto", .bool(let b)), ("path_play", .bool(let b)):
            pathAuto = b
            lastFrameTime = CACurrentMediaTime()
        case ("path_speed", .float(let v)): pathSpeed = min(max(v, -2.0), 2.0)
        case ("path_loop", .string(let s)):
            if let l = Camera3DDescriptor.PathLoop.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { pathLoop = l }
        case ("path_radius", .float(let v)): pathRadius = min(max(v, 0.3), 40.0)
        case ("path_height", .float(let v)): pathHeight = min(max(v, -10.0), 20.0)
        case ("path_look_ahead", .bool(let b)): pathLookAhead = b
        case ("p0_x", .float(let v)) where v.isFinite: p0.x = Float(v)
        case ("p0_y", .float(let v)) where v.isFinite: p0.y = Float(v)
        case ("p0_z", .float(let v)) where v.isFinite: p0.z = Float(v)
        case ("p1_x", .float(let v)) where v.isFinite: p1.x = Float(v)
        case ("p1_y", .float(let v)) where v.isFinite: p1.y = Float(v)
        case ("p1_z", .float(let v)) where v.isFinite: p1.z = Float(v)
        case ("p2_x", .float(let v)) where v.isFinite: p2.x = Float(v)
        case ("p2_y", .float(let v)) where v.isFinite: p2.y = Float(v)
        case ("p2_z", .float(let v)) where v.isFinite: p2.z = Float(v)
        case ("p3_x", .float(let v)) where v.isFinite: p3.x = Float(v)
        case ("p3_y", .float(let v)) where v.isFinite: p3.y = Float(v)
        case ("p3_z", .float(let v)) where v.isFinite: p3.z = Float(v)
        case ("auto_focus", .bool(let b)): autoFocus = b
        case ("focus_distance", .float(let v)): focusDistance = max(0.05, v)
        default: return
        }
        cameraRevision &+= 1
        dirty = true
        updateBadge()
    }

    private func updateBadge() {
        let lens = projection == .perspective ? String(format: "%.0f°", fov) : String(format: "Ortho %.1f", orthoScale)
        if let tgt = resolvedExternalTarget() {
            statusBadge = "\(mode.rawValue) · \(lens) → \(tgt.name)"
        } else {
            statusBadge = "\(mode.rawValue) · \(lens)"
        }
    }

    public func syncMasterClock(delta: Double?) {
        engineClockDelta = delta
    }

    public var isTurntableActive: Bool {
        (mode == .orbit && turntable && abs(turntableSpeed) > 0.01)
            || (mode == .splinePath && pathAuto && abs(pathSpeed) > 1e-4)
    }

    /// Advances orbit turntable or spline camera path once per frame (safe to call before Render3DNode and in Stage3D).
    public func stepTurntableIfNeeded() {
        let now = CACurrentMediaTime()
        let dt: Double
        if let masterDelta = engineClockDelta {
            dt = max(0, masterDelta)
            engineClockDelta = nil
        } else {
            dt = min(max(now - lastFrameTime, 0), 0.1)
        }
        guard dt > 1e-6 else { return }
        lastFrameTime = now
        if mode == .orbit && turntable && abs(turntableSpeed) > 0.01 {
            yaw += turntableSpeed * dt
            if yaw > 360 { yaw -= 360 }
            if yaw < -360 { yaw += 360 }
            cameraRevision &+= 1
            dirty = true
        } else if mode == .splinePath && pathAuto && abs(pathSpeed) > 1e-4 {
            var next = pathProgress + pathSpeed * pathDirection * dt
            switch pathLoop {
            case .loop:
                next = next - floor(next)
            case .pingPong:
                if next >= 1.0 {
                    next = 1.0 - (next - 1.0)
                    pathDirection = -1.0
                } else if next <= 0.0 {
                    next = -next
                    pathDirection = 1.0
                }
                next = min(max(next, 0.0), 1.0)
            case .once:
                next = min(max(next, 0.0), 1.0)
            }
            if abs(next - pathProgress) > 1e-7 {
                pathProgress = next
                cameraRevision &+= 1
                dirty = true
            }
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        stepTurntableIfNeeded()
        guard dirty, let target = outputTexture, let pipe = previewPipeline else { return }
        dirty = false

        var u = ViewfinderUniforms(
            params: SIMD4<Float>(
                mode == .orbit ? 0 : 1,
                projection == .perspective ? 0 : 1,
                Float((fov - 10.0) / 110.0),
                Float(roll * .pi / 180.0)
            ),
            accent: SIMD4<Float>(0.96, 0.42, 0.36, turntable ? 1.0 : 0.0)
        )
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1)
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentBytes(&u, length: MemoryLayout<ViewfinderUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private static let previewMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VFUniforms {
        float4 params; // x=mode, y=proj, z=fovNorm, w=rollRad
        float4 accent;
    };

    struct VSOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex VSOut camPrevVS(uint vid [[vertex_id]]) {
        float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        VSOut o;
        o.pos = float4(p[vid], 0, 1);
        o.uv = p[vid] * 0.5 + 0.5;
        return o;
    }

    fragment float4 camPrevFS(VSOut in [[stage_in]], constant VFUniforms& u [[buffer(0)]]) {
        float2 uv = in.uv;
        float2 p = uv * 2.0 - 1.0;
        p.x *= 16.0 / 9.0;

        // Dark broadcast viewfinder backdrop with subtle vignette
        float vig = smoothstep(1.9, 0.25, length(p));
        float3 col = mix(float3(0.04, 0.045, 0.06), float3(0.085, 0.098, 0.125), vig);

        // Rule-of-thirds guides
        float thirdsX = min(abs(uv.x - 0.3333), abs(uv.x - 0.6667));
        float thirdsY = min(abs(uv.y - 0.3333), abs(uv.y - 0.6667));
        float grid = smoothstep(0.004, 0.001, thirdsX) + smoothstep(0.006, 0.0015, thirdsY);
        col += float3(0.16, 0.20, 0.27) * clamp(grid, 0.0, 1.0) * 0.45;

        // Safe-frame corner brackets
        float2 edge = abs(uv - 0.5);
        float inSafe = step(edge.x, 0.43) * step(edge.y, 0.40);
        float cornerX = smoothstep(0.005, 0.0015, abs(edge.x - 0.43)) * step(0.28, edge.y) * step(edge.y, 0.405);
        float cornerY = smoothstep(0.008, 0.002, abs(edge.y - 0.40)) * step(0.32, edge.x) * step(edge.x, 0.435);
        float brackets = clamp(cornerX + cornerY, 0.0, 1.0);
        col = mix(col, float3(0.86, 0.90, 0.96), brackets * 0.85);

        // Rotated horizon & lens reticle (reflects Roll and FOV)
        float c = cos(u.params.w), s = sin(u.params.w);
        float2 rp = float2(p.x * c - p.y * s, p.x * s + p.y * c);
        float radius = mix(0.24, 0.56, clamp(u.params.z, 0.0, 1.0));
        float ring = smoothstep(0.012, 0.003, abs(length(rp) - radius));
        float crossH = smoothstep(0.008, 0.002, abs(rp.y)) * step(abs(rp.x), 0.12) * step(0.025, abs(rp.x));
        float crossV = smoothstep(0.008, 0.002, abs(rp.x)) * step(abs(rp.y), 0.12) * step(0.025, abs(rp.y));
        float3 retCol = u.params.y > 0.5 ? float3(0.32, 0.78, 0.98) : u.accent.rgb;
        col = mix(col, retCol, clamp(ring * 0.8 + (crossH + crossV) * 0.9, 0.0, 1.0));

        // Top-left live indicator dot
        float dotDist = length(uv - float2(0.11, 0.84));
        float dotMask = smoothstep(0.022, 0.014, dotDist);
        float3 dotCol = u.accent.w > 0.5 ? float3(1.0, 0.28, 0.28) : float3(0.28, 0.86, 0.52);
        col = mix(col, dotCol, dotMask);
        (void)inSafe;
        return float4(col, 1.0);
    }
    """
}
