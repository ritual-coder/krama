import Foundation
import KramaCore
import Metal
import simd

/// Snapshot of a `Light3DNode` consumed by `SatinStageRenderer` and `Render3DNode`.
public struct Light3DDescriptor: @unchecked Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case directional = "Directional"
        case point = "Point"
        case spot = "Spot"
    }

    public var id: NodeID
    public var kind: Kind
    public var enabled: Bool
    public var color: SIMD3<Float>
    public var intensity: Float
    public var position: SIMD3<Float>
    public var target: SIMD3<Float>
    public var radius: Float
    public var angleInner: Float
    public var angleOuter: Float
    public var castShadows: Bool
    public var shadowStrength: Float
    public var shadowRadius: Float
    public var shadowBias: Float
    public var shadowNormalBias: Float
    public var shadowFrustum: Float
    public var goboScale: Float
    public var goboRotation: Float
    public var goboTexture: MTLTexture?
}

/// Spatial **Light 3D** node powering real-time Directional, Point, and Spot lights (with
/// shadow maps and optional Spot gobo projection textures) in Satin PBR 3D Stage and `Render 3D`.
@MainActor
public final class Light3DNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["gobo"]

    public static let defaultParams: [String: ParamValue] = [
        "type": .string(Light3DDescriptor.Kind.directional.rawValue),
        "enabled": .bool(true),
        "color": .string("#FFF7EDFF"),
        "intensity": .float(3.0),
        "pos_x": .float(2.8),
        "pos_y": .float(4.2),
        "pos_z": .float(4.0),
        "target_x": .float(0.0),
        "target_y": .float(0.0),
        "target_z": .float(0.0),
        "radius": .float(18.0),
        "angle_inner": .float(12.0),
        "angle_outer": .float(20.0),
        "gobo_scale": .float(2.0),
        "gobo_rotation": .float(0.0),
        "cast_shadows": .bool(true),
        "shadow_strength": .float(0.75),
        "shadow_radius": .float(2.5),
        "shadow_bias": .float(0.0005),
        "shadow_normal_bias": .float(0.015),
        "shadow_frustum": .float(0.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var stageRevision: UInt64 = 1

    private let context: RenderContext
    private var dirty = true
    private var goboTex: MTLTexture?

    private var kind: Light3DDescriptor.Kind = .directional
    private var enabled: Bool = true
    private var colorHex: String = "#FFF7EDFF"
    private var intensity: Double = 3.0
    private var posX: Double = 2.8
    private var posY: Double = 4.2
    private var posZ: Double = 4.0
    private var targetX: Double = 0.0
    private var targetY: Double = 0.0
    private var targetZ: Double = 0.0
    private var radius: Double = 18.0
    private var angleInner: Double = 12.0
    private var angleOuter: Double = 20.0
    private var goboScale: Double = 2.0
    private var goboRotation: Double = 0.0
    private var castShadows: Bool = true
    private var shadowStrength: Double = 0.75
    private var shadowRadius: Double = 2.5
    private var shadowBias: Double = 0.0005
    private var shadowNormalBias: Double = 0.015
    private var shadowFrustum: Double = 0.0

    private struct PreviewUniforms {
        var color: SIMD4<Float>
        var params: SIMD4<Float>  // x=kindIdx, y=intensityNorm, z=enabled, w=hasGobo
    }

    private lazy var previewPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.previewMetalSource, options: nil),
              let vs = lib.makeFunction(name: "lightPrevVS"),
              let fs = lib.makeFunction(name: "lightPrevFS") else { return nil }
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
        self.statusBadge = "Directional · 3.0"
    }

    public var needsRender: Bool { dirty }

    public func markDirty() {
        dirty = true
        stageRevision &+= 1
    }

    /// World-space light position used by 3D Stage gizmos, picking, and framing.
    public var worldPosition: SIMD3<Float> {
        SIMD3<Float>(Float(posX), Float(posY), Float(posZ))
    }

    /// Translates the light source in world space (keeps look-at target aimed at subject).
    public func translateBy(_ delta: SIMD3<Float>) {
        guard simd_length_squared(delta) > 1e-12 else { return }
        posX += Double(delta.x)
        posY += Double(delta.y)
        posZ += Double(delta.z)
        stageRevision &+= 1
        dirty = true
    }

    /// Rotates the light's aim direction (`target - pos`) around world Y (`deg.y`) and local right (`deg.x`).
    public func rotateBy(deltaDegrees deg: SIMD3<Float>) {
        guard simd_length_squared(deg) > 1e-10, kind != .point else { return }
        let pos = worldPosition
        let tgt = SIMD3<Float>(Float(targetX), Float(targetY), Float(targetZ))
        var dir = tgt - pos
        let rawLen = simd_length(dir)
        let len = max(0.5, rawLen)
        dir = rawLen > 1e-5 ? (dir / rawLen) : SIMD3<Float>(0, 0, -1)
        if abs(deg.y) > 1e-5 {
            let qY = simd_quatf(angle: deg.y * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0))
            dir = qY.act(dir)
        }
        if abs(deg.x) > 1e-5 {
            let up = abs(dir.y) > 0.99 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
            let right = simd_normalize(simd_cross(dir, up))
            let qX = simd_quatf(angle: deg.x * .pi / 180.0, axis: right)
            dir = qX.act(dir)
        }
        if abs(deg.z) > 1e-5 {
            let qZ = simd_quatf(angle: deg.z * .pi / 180.0, axis: SIMD3<Float>(0, 0, 1))
            dir = qZ.act(dir)
        }
        let newTgt = pos + simd_normalize(dir) * len
        targetX = Double(newTgt.x)
        targetY = Double(newTgt.y)
        targetZ = Double(newTgt.z)
        stageRevision &+= 1
        dirty = true
    }

    /// Scales light cone / falloff radius / intensity (`Spot`: cone angle + radius, `Point`: radius, `Directional`: intensity).
    public func scaleUniformlyBy(factor: Double) {
        guard factor.isFinite, factor > 0.001 else { return }
        switch kind {
        case .spot:
            angleOuter = min(max(angleOuter * factor, 3.0), 89.0)
            angleInner = min(max(angleInner * factor, 1.0), angleOuter - 1.0)
            radius = min(max(radius * factor, 0.5), 100.0)
        case .point:
            radius = min(max(radius * factor, 0.5), 100.0)
        case .directional:
            intensity = min(max(intensity * factor, 0.05), 50.0)
        }
        statusBadge = "\(kind.rawValue) · \(String(format: "%.1f", intensity))"
        stageRevision &+= 1
        dirty = true
    }

    public func scaleAxis(_ axis: Int, factor: Double) {
        scaleUniformlyBy(factor: factor)
    }

    public var descriptor: Light3DDescriptor {
        let c = RGBColor(hex: colorHex) ?? RGBColor(r: 1, g: 0.97, b: 0.93, a: 1)
        return Light3DDescriptor(
            id: id,
            kind: kind,
            enabled: enabled,
            color: SIMD3(Float(c.r), Float(c.g), Float(c.b)),
            intensity: Float(intensity),
            position: SIMD3(Float(posX), Float(posY), Float(posZ)),
            target: SIMD3(Float(targetX), Float(targetY), Float(targetZ)),
            radius: Float(max(0.1, radius)),
            angleInner: Float(min(angleInner, angleOuter - 0.5)),
            angleOuter: Float(max(angleOuter, 1.0)),
            castShadows: castShadows,
            shadowStrength: Float(shadowStrength),
            shadowRadius: Float(shadowRadius),
            shadowBias: Float(shadowBias),
            shadowNormalBias: Float(shadowNormalBias),
            shadowFrustum: Float(shadowFrustum),
            goboScale: Float(max(0.1, goboScale)),
            goboRotation: Float(goboRotation),
            goboTexture: goboTex
        )
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["gobo"]
        if next !== goboTex {
            goboTex = next
            stageRevision &+= 1
            dirty = true
        }
    }

    public var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            ParamSpec("type", .choice(Light3DDescriptor.Kind.allCases.map(\.rawValue)), "Light source type: Directional, Point, or Spot", group: "Light"),
            ParamSpec("enabled", .bool, "Enable or disable this light", group: "Light"),
            ParamSpec("color", .color, "Light color (RGBA)", group: "Light"),
            ParamSpec("intensity", .number(0...50), "Light intensity multiplier", group: "Light", step: 0.1, unbounded: true),
            ParamSpec("pos_x", .number(-30...30), "Light world X position", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("pos_y", .number(-30...30), "Light world Y position", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("pos_z", .number(-30...30), "Light world Z position", group: "Transform", step: 0.1, unbounded: true),
        ]
        if kind != .point {
            specs += [
                ParamSpec("target_x", .number(-30...30), "Aim target X", group: "Transform", step: 0.1, unbounded: true),
                ParamSpec("target_y", .number(-30...30), "Aim target Y", group: "Transform", step: 0.1, unbounded: true),
                ParamSpec("target_z", .number(-30...30), "Aim target Z", group: "Transform", step: 0.1, unbounded: true),
            ]
        }
        if kind != .directional {
            specs.append(ParamSpec("radius", .number(0.1...100), "Attenuation / falloff range", group: "Light", step: 0.5, unbounded: true))
        }
        if kind == .spot {
            specs += [
                ParamSpec("angle_inner", .number(1...88), "Spot inner bright cone angle (degrees)", group: "Spot", step: 0.5),
                ParamSpec("angle_outer", .number(2...89), "Spot outer falloff cone angle (degrees)", group: "Spot", step: 0.5),
                ParamSpec("gobo_scale", .number(0.25...16.0), "Gobo projection tiling / zoom scale", group: "Spot", step: 0.1),
                ParamSpec("gobo_rotation", .number(-180...180), "Gobo projection rotation (degrees)", group: "Spot", step: 1.0),
            ]
        }
        specs += [
            ParamSpec("cast_shadows", .bool, "Cast real-time GPU shadow map", group: "Shadows"),
            ParamSpec("shadow_strength", .number(0...1), "Shadow darkness (0 to 1)", group: "Shadows", step: 0.02),
            ParamSpec("shadow_radius", .number(0...8), "PCF shadow edge softness", group: "Shadows", step: 0.1),
            ParamSpec("shadow_bias", .number(0...0.01), "Shadow depth bias", group: "Shadows", step: 0.0001),
            ParamSpec("shadow_normal_bias", .number(0...0.1), "Shadow normal offset bias", group: "Shadows", step: 0.002),
            ParamSpec("shadow_frustum", .number(0...60), "Directional shadow half-extent (0 = auto-fit scene bounds)", group: "Shadows", step: 0.5),
        ]
        return specs
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "type": .string(kind.rawValue)
        case "enabled": .bool(enabled)
        case "color": .string(colorHex)
        case "intensity": .float(intensity)
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "pos_z": .float(posZ)
        case "target_x": .float(targetX)
        case "target_y": .float(targetY)
        case "target_z": .float(targetZ)
        case "radius": .float(radius)
        case "angle_inner": .float(angleInner)
        case "angle_outer": .float(angleOuter)
        case "gobo_scale": .float(goboScale)
        case "gobo_rotation": .float(goboRotation)
        case "cast_shadows": .bool(castShadows)
        case "shadow_strength": .float(shadowStrength)
        case "shadow_radius": .float(shadowRadius)
        case "shadow_bias": .float(shadowBias)
        case "shadow_normal_bias": .float(shadowNormalBias)
        case "shadow_frustum": .float(shadowFrustum)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("type", .string(let s)):
            if let k = Light3DDescriptor.Kind.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { kind = k }
        case ("enabled", .bool(let b)): enabled = b
        case ("color", .string(let s)): if let c = RGBColor(hex: s) { colorHex = c.hex }
        case ("intensity", .float(let v)): intensity = max(0, v)
        case ("pos_x", .float(let v)): posX = v
        case ("pos_y", .float(let v)): posY = v
        case ("pos_z", .float(let v)): posZ = v
        case ("target_x", .float(let v)): targetX = v
        case ("target_y", .float(let v)): targetY = v
        case ("target_z", .float(let v)): targetZ = v
        case ("radius", .float(let v)): radius = max(0.1, v)
        case ("angle_inner", .float(let v)): angleInner = min(max(v, 1), 88)
        case ("angle_outer", .float(let v)): angleOuter = min(max(v, 2), 89)
        case ("gobo_scale", .float(let v)): goboScale = min(max(v, 0.1), 32.0)
        case ("gobo_rotation", .float(let v)): goboRotation = v
        case ("cast_shadows", .bool(let b)): castShadows = b
        case ("shadow_strength", .float(let v)): shadowStrength = min(max(v, 0), 1)
        case ("shadow_radius", .float(let v)): shadowRadius = min(max(v, 0), 8)
        case ("shadow_bias", .float(let v)): shadowBias = min(max(v, 0), 0.01)
        case ("shadow_normal_bias", .float(let v)): shadowNormalBias = min(max(v, 0), 0.1)
        case ("shadow_frustum", .float(let v)): shadowFrustum = min(max(v, 0), 60)
        default: return
        }
        statusBadge = enabled ? String(format: "%@ · %.1f", kind.rawValue, intensity) : "\(kind.rawValue) · off"
        stageRevision &+= 1
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard dirty else { return }
        dirty = false
        guard let dst = outputTexture, let pso = previewPipeline else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.06, 0.08, 1.0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let c = RGBColor(hex: colorHex) ?? RGBColor(r: 1, g: 0.97, b: 0.93, a: 1)
        let kindIdx: Float = switch kind {
        case .directional: 0
        case .point: 1
        case .spot: 2
        }
        var u = PreviewUniforms(
            color: SIMD4(Float(c.r), Float(c.g), Float(c.b), Float(c.a)),
            params: SIMD4(kindIdx, Float(min(intensity / 5.0, 2.0)), enabled ? 1.0 : 0.15, goboTex != nil ? 1.0 : 0.0)
        )
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&u, length: MemoryLayout<PreviewUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let previewMetalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    struct U { float4 color; float4 params; };
    vertex V lightPrevVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o;
    }
    fragment float4 lightPrevFS(V in [[stage_in]], constant U& u [[buffer(0)]]) {
        float2 q = (in.uv - 0.5) * float2(1.777, 1.0);
        float3 bg = float3(0.05, 0.06, 0.08);
        float glow = 0.0;
        if (u.params.x < 0.5) {
            // Directional sun beams
            float d = length(q - float2(-0.32, -0.18));
            float rays = 0.5 + 0.5 * cos(atan2(q.y + 0.18, q.x + 0.32) * 8.0);
            glow = exp(-d * 4.2) + exp(-d * 2.2) * rays * 0.25;
        } else if (u.params.x < 1.5) {
            // Omnidirectional point orb
            float d = length(q);
            glow = exp(-d * 3.8) + 0.35 * exp(-d * 11.0);
        } else {
            // Spot cone beam
            float2 rel = q - float2(0.0, -0.32);
            float cone = smoothstep(0.55, 0.12, abs(rel.x) / max(rel.y + 0.18, 0.08)) * smoothstep(-0.05, 0.15, rel.y);
            glow = cone * exp(-length(rel) * 1.9) + exp(-length(rel) * 10.0);
        }
        float3 col = bg + u.color.rgb * glow * (0.45 + 0.55 * u.params.y) * u.params.z;
        return float4(col / (1.0 + col * 0.35), 1.0);
    }
    """
}
