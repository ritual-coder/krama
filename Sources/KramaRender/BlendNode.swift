import Foundation
import KramaCore
import Metal

/// Dedicated 2-input (+ optional mask) GPU compositing node in the Patchbay **Composite** category.
/// Supports all 14 Photoshop/W3C blend modes in a 16-bit float (`rgba16Float`) pipeline so
/// `clamp_output = false` preserves HDR headroom (e.g. `Add` driving downstream bloom).
@MainActor
public final class BlendNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["base", "blend", "mask"]

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string(BlendMode.normal.label),
        "opacity": .float(1.0),
        "swap_inputs": .bool(false),
        "preserve_alpha": .bool(false),
        "clamp_output": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var dirty = true

    private var mode: BlendMode = .normal
    private var opacity: Double = 1.0
    private var swapInputs: Bool = false
    private var preserveAlpha: Bool = false
    private var clampOutput: Bool = false
    private var defaultSize = (width: 1280, height: 720)

    private struct BlendUniforms {
        var mode: Int32
        var opacity: Float
        var hasMask: Int32
        var preserveAlpha: Int32
        var clampOutput: Int32
        var hasBase: Int32
        var hasBlend: Int32
        var pad0: Int32 = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "blendVS"),
              let fs = lib.makeFunction(name: "blendFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = .rgba16Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var fallbackBlackTex: MTLTexture? = {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        var px: [UInt8] = [0, 0, 0, 0]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return tex
    }()

    private lazy var fallbackWhiteTex: MTLTexture? = {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        var px: [UInt8] = [255, 255, 255, 255]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return tex
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: defaultSize.width, height: defaultSize.height, format: .rgba16Float)
    }

    public var needsRender: Bool { dirty }
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures
        dirty = true
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("mode", .choice(BlendMode.choiceLabels), "Compositing blend mode", group: "Blend"),
            ParamSpec("opacity", .number(0.0...1.0), "Blend opacity (0 to 1)", group: "Blend", step: 0.005),
            ParamSpec("swap_inputs", .bool, "Swap Base and Blend inputs", group: "Blend"),
            ParamSpec("preserve_alpha", .bool, "Keep Base alpha untouched instead of combining alphas", group: "Blend"),
            ParamSpec("clamp_output", .bool, "Clamp RGB output to 0...1 (leave false in 16-bit float pipelines for HDR bloom)", group: "Blend"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(mode.label)
        case "opacity": .float(opacity)
        case "swap_inputs": .bool(swapInputs)
        case "preserve_alpha": .bool(preserveAlpha)
        case "clamp_output": .bool(clampOutput)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)):
            if let m = BlendMode.from(label: s) { mode = m }
        case ("opacity", .float(let v)):
            opacity = min(max(v, 0.0), 1.0)
        case ("swap_inputs", .bool(let b)):
            swapInputs = b
        case ("preserve_alpha", .bool(let b)):
            preserveAlpha = b
        case ("clamp_output", .bool(let b)):
            clampOutput = b
        default:
            return
        }
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let rawBase = inputs["base"]
        let rawBlend = inputs["blend"]
        let baseTex = swapInputs ? rawBlend : rawBase
        let blendTex = swapInputs ? rawBase : rawBlend
        let maskTex = inputs["mask"]

        let targetW = max(1, baseTex?.width ?? blendTex?.width ?? defaultSize.width)
        let targetH = max(1, baseTex?.height ?? blendTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH, format: .rgba16Float)
        }
        guard let dst = outputTexture, let pso = pipeline else { return }

        if rawBase == nil && rawBlend == nil {
            statusBadge = "connect base & blend"
        } else if rawBase == nil || rawBlend == nil {
            statusBadge = rawBase == nil ? "missing base" : "missing blend"
        } else {
            statusBadge = mode.label
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        var u = BlendUniforms(
            mode: mode.id,
            opacity: Float(opacity),
            hasMask: maskTex != nil ? 1 : 0,
            preserveAlpha: preserveAlpha ? 1 : 0,
            clampOutput: clampOutput ? 1 : 0,
            hasBase: baseTex != nil ? 1 : 0,
            hasBlend: blendTex != nil ? 1 : 0
        )

        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(baseTex ?? fallbackBlackTex, index: 0)
        enc.setFragmentTexture(blendTex ?? fallbackBlackTex, index: 1)
        enc.setFragmentTexture(maskTex ?? fallbackWhiteTex, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<BlendUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BlendV {
        float4 position [[position]];
        float2 uv;
    };

    struct BlendUniforms {
        int mode;
        float opacity;
        int hasMask;
        int preserveAlpha;
        int clampOutput;
        int hasBase;
        int hasBlend;
        int pad0;
    };

    vertex BlendV blendVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        BlendV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    static inline float3 applyBlendOp(float3 b, float3 f, int mode, bool doClamp) {
        switch (mode) {
        case 1: return doClamp ? min(b + f, 1.0) : (b + f);                      // Add (HDR when unclamped)
        case 2: return 1.0 - (1.0 - b) * (1.0 - f);                              // Screen
        case 3: return b * f;                                                    // Multiply
        case 4: {                                                                // Overlay
            float3 lo = 2.0 * b * f;
            float3 hi = 1.0 - 2.0 * (1.0 - b) * (1.0 - f);
            return mix(lo, hi, step(0.5, b));
        }
        case 5: return abs(b - f);                                               // Difference
        case 6: return min(b, f);                                                // Darken
        case 7: return max(b, f);                                                // Lighten
        case 8: return doClamp ? max(b - f, 0.0) : (b - f);                      // Subtract
        case 9: return b + f - 2.0 * b * f;                                      // Exclusion
        case 10: {                                                               // Color Burn
            float3 inv = 1.0 - (1.0 - b) / max(f, float3(1e-5));
            return select(doClamp ? clamp(inv, 0.0, 1.0) : max(inv, float3(0.0)), float3(0.0), f <= 1e-5);
        }
        case 11: {                                                               // Color Dodge
            float3 res = b / max(1.0 - f, float3(1e-4));
            return select(doClamp ? clamp(res, 0.0, 1.0) : min(res, float3(16.0)), float3(1.0), f >= 1.0 - 1e-4);
        }
        case 12: {                                                               // Soft Light (W3C)
            float3 d = select(sqrt(max(b, float3(0.0))), ((16.0 * b - 12.0) * b + 4.0) * b, b <= 0.25);
            float3 lo = b - (1.0 - 2.0 * f) * b * (1.0 - b);
            float3 hi = b + (2.0 * f - 1.0) * (d - b);
            return mix(lo, hi, step(0.5, f));
        }
        case 13: {                                                               // Hard Light
            float3 lo = 2.0 * b * f;
            float3 hi = 1.0 - 2.0 * (1.0 - b) * (1.0 - f);
            return mix(lo, hi, step(0.5, f));
        }
        default: return f;                                                       // Normal
        }
    }

    fragment float4 blendFS(
        BlendV in [[stage_in]],
        texture2d<float> baseTex [[texture(0)]],
        texture2d<float> blendTex [[texture(1)]],
        texture2d<float> maskTex [[texture(2)]],
        constant BlendUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 baseS = u.hasBase != 0 ? baseTex.sample(s, in.uv) : float4(0.0);
        float4 blendS = u.hasBlend != 0 ? blendTex.sample(s, in.uv) : float4(0.0);

        float maskWeight = 1.0;
        if (u.hasMask != 0) {
            float4 m = maskTex.sample(s, in.uv);
            maskWeight = clamp(dot(m.rgb, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
        }

        // Unpremultiply safely if alpha > 0 so blend equations operate in straight color space
        float3 baseRGB = baseS.a > 1e-5 ? (baseS.rgb / baseS.a) : baseS.rgb;
        float3 blendRGB = blendS.a > 1e-5 ? (blendS.rgb / blendS.a) : blendS.rgb;

        bool doClamp = u.clampOutput != 0;
        float3 blended = applyBlendOp(baseRGB, blendRGB, u.mode, doClamp);

        float factor = clamp(u.opacity * maskWeight * blendS.a, 0.0, 1.0);
        float3 outRGB = mix(baseRGB, blended, factor);
        float outA = u.preserveAlpha != 0 ? baseS.a : clamp(baseS.a + factor * (1.0 - baseS.a), 0.0, 1.0);

        if (doClamp) {
            outRGB = clamp(outRGB, 0.0, 1.0);
        }
        // Output premultiplied RGBA for Krama's compositor
        return float4(outRGB * outA, outA);
    }
    """
}
