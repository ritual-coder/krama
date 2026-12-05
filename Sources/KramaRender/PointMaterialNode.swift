import Foundation
import KramaCore
import Metal
import simd

/// GPU Point / Sprite material descriptor shared between `PointMaterialNode` (`pointmat`),
/// `Particles3DNode`, `Model3DNode`, and `Render3DNode`.
public struct PointMaterialDescriptor: @unchecked Sendable {
    public enum Shape: String, CaseIterable, Sendable {
        case circle = "Circle"
        case soft = "Soft"
        case ring = "Ring"
        case square = "Square"
        case star = "Star"

        public var rawKind: UInt32 {
            switch self {
            case .soft: 0
            case .circle: 2
            case .ring: 3
            case .square: 4
            case .star: 5
            }
        }
    }

    public enum BlendMode: String, CaseIterable, Sendable {
        case alpha = "Alpha"
        case additive = "Additive"
        case screen = "Screen"
        case opaque = "Opaque"

        public var rawKind: UInt32 {
            switch self {
            case .alpha: 0
            case .additive: 1
            case .screen: 2
            case .opaque: 3
            }
        }
    }

    public var shape: Shape
    public var startColor: SIMD4<Float> // sRGB 0...1
    public var endColor: SIMD4<Float>   // sRGB 0...1
    public var opacity: Float
    public var glow: Float
    public var sizeScale: Float
    public var blendMode: BlendMode
    public var softness: Float
    public var edgeSoftness: Float
    public var sortParticles: Bool
    public var spriteTexture: MTLTexture?
    public var revision: UInt64

    public init(
        shape: Shape = .circle,
        startColor: SIMD4<Float> = SIMD4(1, 1, 1, 1),
        endColor: SIMD4<Float> = SIMD4(1, 1, 1, 1),
        opacity: Float = 1.0,
        glow: Float = 1.0,
        sizeScale: Float = 1.0,
        blendMode: BlendMode = .alpha,
        softness: Float = 0.08,
        edgeSoftness: Float = 0.28,
        sortParticles: Bool = true,
        spriteTexture: MTLTexture? = nil,
        revision: UInt64 = 1
    ) {
        self.shape = shape
        self.startColor = startColor
        self.endColor = endColor
        self.opacity = opacity
        self.glow = glow
        self.sizeScale = sizeScale
        self.blendMode = blendMode
        self.softness = softness
        self.edgeSoftness = edgeSoftness
        self.sortParticles = sortParticles
        self.spriteTexture = spriteTexture
        self.revision = revision
    }
}

/// Spatial **Point Material** node (`pointmat`) for styling `Particles3DNode` (points & billboards)
/// in the Patchbay. Connect `pointmat:mat -> particles3d:material`, and optionally wire any 2D texture
/// (`noise`, `shape2d`, `shader`, image) into `pointmat:sprite`.
@MainActor
public final class PointMaterialNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["sprite"]

    public static let defaultParams: [String: ParamValue] = [
        "shape": .string(PointMaterialDescriptor.Shape.circle.rawValue),
        "start_color": .string("#FF9436FF"),
        "end_color": .string("#3B82F6FF"),
        "opacity": .float(1.0),
        "glow": .float(1.2),
        "size_scale": .float(1.0),
        "blend_mode": .string(PointMaterialDescriptor.BlendMode.additive.rawValue),
        "softness": .float(0.12),
        "edge_softness": .float(0.28),
        "sort_particles": .bool(true),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var materialRevision: UInt64 = 1

    private let context: RenderContext
    private var dirty = true
    private var spriteTexture: MTLTexture?

    private var shape: PointMaterialDescriptor.Shape = .circle
    private var startColorHex: String = "#FF9436FF"
    private var endColorHex: String = "#3B82F6FF"
    private var opacity: Double = 1.0
    private var glow: Double = 1.2
    private var sizeScale: Double = 1.0
    private var blendMode: PointMaterialDescriptor.BlendMode = .additive
    private var softness: Double = 0.12
    private var edgeSoftness: Double = 0.28
    private var sortParticles: Bool = true

    private var previewPipeline: MTLRenderPipelineState?
    private var previewSampler: MTLSamplerState?
    private var fallbackTexture: MTLTexture?

    private struct PreviewUniforms {
        var startColor: SIMD4<Float>
        var endColor: SIMD4<Float>
        var params: SIMD4<Float> // x = glow, y = edgeSoftness, z = sizeScale, w = opacity
        var flags: SIMD4<UInt32> // x = shapeKind, y = blendKind, z = hasSprite, w = 0
    }

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 512, height: 512)
        updateStatusBadge()
    }

    private func updateStatusBadge() {
        let shapeLabel = spriteTexture != nil ? "Sprite" : shape.rawValue
        statusBadge = "Points · \(shapeLabel) · \(blendMode.rawValue)"
    }

    public var needsRender: Bool { dirty }

    public func markDirty() { dirty = true }

    public var descriptor: PointMaterialDescriptor {
        let c0 = RGBColor(hex: startColorHex) ?? RGBColor(r: 1.0, g: 0.58, b: 0.21, a: 1.0)
        let c1 = RGBColor(hex: endColorHex) ?? RGBColor(r: 0.23, g: 0.51, b: 0.96, a: 1.0)
        return PointMaterialDescriptor(
            shape: shape,
            startColor: SIMD4(Float(c0.r), Float(c0.g), Float(c0.b), Float(c0.a)),
            endColor: SIMD4(Float(c1.r), Float(c1.g), Float(c1.b), Float(c1.a)),
            opacity: Float(min(max(opacity, 0.0), 1.0)),
            glow: Float(max(0.0, glow)),
            sizeScale: Float(min(max(sizeScale, 0.05), 10.0)),
            blendMode: blendMode,
            softness: Float(max(0.0, softness)),
            edgeSoftness: Float(min(max(edgeSoftness, 0.01), 1.0)),
            sortParticles: sortParticles,
            spriteTexture: spriteTexture,
            revision: materialRevision
        )
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["sprite"]
        guard next !== spriteTexture else { return }
        spriteTexture = next
        materialRevision &+= 1
        updateStatusBadge()
        dirty = true
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("shape", .choice(PointMaterialDescriptor.Shape.allCases.map(\.rawValue)),
                      "Point primitive shape (overridden when a sprite texture is wired)", group: "Point Material"),
            ParamSpec("start_color", .color, "Birth / primary point color (RGBA)", group: "Point Material"),
            ParamSpec("end_color", .color, "End-of-life point color (interpolated over particle age)", group: "Point Material"),
            ParamSpec("opacity", .number(0.0...1.0), "Point alpha opacity", group: "Point Material", step: 0.02),
            ParamSpec("glow", .number(0.0...5.0), "HDR brightness / bloom glow multiplier", group: "Point Material", step: 0.05),
            ParamSpec("size_scale", .number(0.1...5.0), "Point size multiplier", group: "Point Material", step: 0.05),
            ParamSpec("edge_softness", .number(0.01...1.0), "Edge feathering / anti-alias width", group: "Point Material", step: 0.02),
            ParamSpec("blend_mode", .choice(PointMaterialDescriptor.BlendMode.allCases.map(\.rawValue)),
                      "Compositing blend mode (Alpha, Additive, Screen, Opaque)", group: "Blending"),
            ParamSpec("softness", .number(0.0...2.0), "Soft-particle scene depth fade distance", group: "Blending", step: 0.02),
            ParamSpec("sort_particles", .bool, "Back-to-front GPU 16-bit radix sort for Alpha / Screen blending", group: "Blending"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "shape": .string(shape.rawValue)
        case "start_color": .string(startColorHex)
        case "end_color": .string(endColorHex)
        case "opacity": .float(opacity)
        case "glow": .float(glow)
        case "size_scale": .float(sizeScale)
        case "blend_mode": .string(blendMode.rawValue)
        case "softness": .float(softness)
        case "edge_softness": .float(edgeSoftness)
        case "sort_particles": .bool(sortParticles)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("shape", .string(let s)):
            guard let next = PointMaterialDescriptor.Shape.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            shape = next
        case ("start_color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            startColorHex = c.hex
        case ("end_color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            endColorHex = c.hex
        case ("opacity", .float(let v)) where v.isFinite:
            opacity = min(max(v, 0.0), 1.0)
        case ("glow", .float(let v)) where v.isFinite:
            glow = min(max(v, 0.0), 10.0)
        case ("size_scale", .float(let v)) where v.isFinite:
            sizeScale = min(max(v, 0.05), 10.0)
        case ("blend_mode", .string(let s)):
            guard let next = PointMaterialDescriptor.BlendMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            blendMode = next
        case ("softness", .float(let v)) where v.isFinite:
            softness = min(max(v, 0.0), 5.0)
        case ("edge_softness", .float(let v)) where v.isFinite:
            edgeSoftness = min(max(v, 0.01), 1.0)
        case ("sort_particles", .bool(let b)):
            sortParticles = b
        default:
            return
        }
        materialRevision &+= 1
        updateStatusBadge()
        dirty = true
    }

    private func ensurePreviewPipeline() {
        guard previewPipeline == nil else { return }
        guard let lib = try? context.device.makeLibrary(source: Self.previewMetalSource, options: nil),
              let vf = lib.makeFunction(name: "pointMatPreviewVS"),
              let ff = lib.makeFunction(name: "pointMatPreviewFS") else { return }
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "KramaPointMaterial.Preview"
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        previewPipeline = try? context.device.makeRenderPipelineState(descriptor: desc)

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        previewSampler = context.device.makeSamplerState(descriptor: sd)

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        td.usage = [.shaderRead]
        fallbackTexture = context.device.makeTexture(descriptor: td)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard dirty else { return }
        dirty = false
        ensurePreviewPipeline()
        guard let dst = outputTexture,
              let pipe = previewPipeline,
              let sampler = previewSampler,
              let fallback = fallbackTexture else { return }

        let d = descriptor
        var uniforms = PreviewUniforms(
            startColor: RenderContext.srgbToLinear4(d.startColor),
            endColor: RenderContext.srgbToLinear4(d.endColor),
            params: SIMD4(d.glow, d.edgeSoftness, d.sizeScale, d.opacity),
            flags: SIMD4(d.shape.rawKind, d.blendMode.rawKind, d.spriteTexture != nil ? 1 : 0, 0)
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dst
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.06, 0.08, 1.0)

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.label = "KramaPointMaterial.Preview"
        enc.setRenderPipelineState(pipe)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<PreviewUniforms>.stride, index: 0)
        enc.setFragmentTexture(d.spriteTexture ?? fallback, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let previewMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct PreviewUniforms {
        float4 startColor;
        float4 endColor;
        float4 params; // x = glow, y = edgeSoftness, z = sizeScale, w = opacity
        uint4 flags;   // x = shapeKind, y = blendKind, z = hasSprite, w = 0
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VOut pointMatPreviewVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    static float evalPointShape(float2 local, uint shapeKind, float edgeSoft) {
        float r = length(local);
        float feather = clamp(edgeSoft, 0.02, 0.95);
        if (shapeKind == 0u) { // Soft
            float f = saturate(1.0 - r);
            return f * f;
        } else if (shapeKind == 3u) { // Ring
            float outer = 1.0 - smoothstep(1.0 - feather * 0.6, 1.0, r);
            float inner = smoothstep(0.45 - feather * 0.4, 0.58, r);
            return outer * inner;
        } else if (shapeKind == 4u) { // Square
            float d = max(abs(local.x), abs(local.y));
            return 1.0 - smoothstep(1.0 - feather, 1.0, d);
        } else if (shapeKind == 5u) { // Star
            float a = atan2(local.y, local.x);
            float rays = 0.55 + 0.45 * cos(a * 4.0);
            float starDist = r / max(rays, 0.22);
            return saturate(1.0 - smoothstep(0.55 - feather * 0.35, 1.0, starDist));
        } else { // Circle (2u)
            return 1.0 - smoothstep(1.0 - feather, 1.0, r);
        }
    }

    fragment float4 pointMatPreviewFS(
        VOut in [[stage_in]],
        constant PreviewUniforms &u [[buffer(0)]],
        texture2d<float, access::sample> sprite [[texture(0)]],
        sampler s [[sampler(0)]]
    ) {
        // Subtle dark studio background with faint grid
        float2 p = in.uv * 2.0 - 1.0;
        float bgGrad = saturate(1.0 - length(p) * 0.55);
        float3 col = mix(float3(0.03, 0.035, 0.05), float3(0.075, 0.085, 0.11), bgGrad);

        // Render a pleasing cluster of 28 preview points spanning t = 0..1 (start_color -> end_color)
        float sizeMul = clamp(u.params.z, 0.35, 2.2);
        float glow = max(0.0, u.params.x);
        float opacity = saturate(u.params.w);
        uint blendKind = u.flags.y;

        for (int i = 0; i < 28; i++) {
            float fi = float(i);
            float t = fi / 27.0;
            float angle = fi * 2.39996323; // golden angle spiral
            float rad = (i == 0) ? 0.0 : (0.14 + 0.62 * sqrt(t));
            float2 center = float2(cos(angle), sin(angle)) * rad;
            float ptSize = ((i == 0) ? 0.24 : mix(0.11, 0.045, t)) * sizeMul;
            float2 local = (p - center) / max(ptSize, 1e-4);
            if (any(abs(local) > 1.0)) { continue; }

            float4 sampleCol;
            if (u.flags.z != 0u) {
                float2 st = float2(local.x * 0.5 + 0.5, 0.5 - local.y * 0.5);
                sampleCol = sprite.sample(s, st);
            } else {
                float cov = evalPointShape(local, u.flags.x, u.params.y);
                sampleCol = float4(cov, cov, cov, cov);
            }

            float4 tint = mix(u.startColor, u.endColor, t);
            float a = sampleCol.a * tint.a * opacity;
            float3 srcRGB = sampleCol.rgb * tint.rgb * (0.75 + glow * 0.55);

            if (blendKind == 1u) { // Additive
                col += srcRGB * a;
            } else if (blendKind == 2u) { // Screen
                col = 1.0 - (1.0 - saturate(col)) * (1.0 - saturate(srcRGB * a));
            } else if (blendKind == 3u) { // Opaque
                if (a >= 0.45) { col = srcRGB / max(sampleCol.a, 1e-4); }
            } else { // Alpha
                col = mix(col, srcRGB / max(sampleCol.a, 1e-4), a);
            }
        }

        // ACES-like soft shoulder + sRGB display encoding
        float3 mapped = (col * (2.51 * col + 0.03)) / (col * (2.43 * col + 0.59) + 0.14);
        float3 srgb = pow(saturate(mapped), float3(1.0 / 2.2));
        return float4(srgb, 1.0);
    }
    """
}
