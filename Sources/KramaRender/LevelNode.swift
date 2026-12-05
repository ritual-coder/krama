import Foundation
import KramaCore
import Metal
import simd

/// 2D GPU **Level** color grading node (`level`) in the Patchbay **Texture** category.
/// Runs all grading math (input/output black & white levels, exposure, brightness,
/// linear 18%-grey contrast, gamma, Rec.709 saturation, and Rodrigues linear hue rotation)
/// in linear HDR 16-bit float (`rgba16Float`) space without clipping highlights > 1.0.
@MainActor
public final class LevelNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in", "mask"]

    public static let defaultParams: [String: ParamValue] = [
        "brightness": .float(0.0),
        "exposure": .float(0.0),
        "contrast": .float(1.0),
        "gamma": .float(1.0),
        "saturation": .float(1.0),
        "hue": .float(0.0),
        "in_black": .float(0.0),
        "in_white": .float(1.0),
        "out_black": .float(0.0),
        "out_white": .float(1.0),
        "invert": .bool(false),
        "linear_hdr": .bool(true),
        "clamp_output": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var brightness: Double = 0.0
    private var exposure: Double = 0.0
    private var contrast: Double = 1.0
    private var gamma: Double = 1.0
    private var saturation: Double = 1.0
    private var hueDeg: Double = 0.0
    private var inBlack: Double = 0.0
    private var inWhite: Double = 1.0
    private var outBlack: Double = 0.0
    private var outWhite: Double = 1.0
    private var invert: Bool = false
    private var linearHDR: Bool = true
    private var clampOutput: Bool = false

    private struct LevelUniforms {
        var brightness: Float
        var exposure: Float
        var contrast: Float
        var gamma: Float
        var saturation: Float
        var hueRad: Float
        var inBlack: Float
        var inWhite: Float
        var outBlack: Float
        var outWhite: Float
        var invert: Int32
        var linearHDR: Int32
        var clampOutput: Int32
        var hasSrc: Int32
        var hasMask: Int32
        var pad0: Int32 = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "levelVS"),
              let fs = lib.makeFunction(name: "levelFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaLevel.Pipeline"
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
        updateStatusBadge()
    }

    public var needsRender: Bool { dirty }
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures
        updateStatusBadge()
        dirty = true
    }

    private func updateStatusBadge() {
        if inputs["in"] == nil {
            statusBadge = "connect in"
        } else {
            statusBadge = linearHDR ? "Linear HDR" : "Direct"
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("brightness", .number(-1.0...1.0), "Linear lift / brightness offset", group: "Tone", step: 0.005),
            ParamSpec("exposure", .number(-6.0...6.0), "Exposure adjustment in stops (2^EV)", group: "Tone", step: 0.05),
            ParamSpec("contrast", .number(0.0...4.0), "Contrast pivot around linear 18% middle grey", group: "Tone", step: 0.01),
            ParamSpec("gamma", .number(0.1...4.0), "Midtone gamma power curve (1.0 = neutral)", group: "Tone", step: 0.01),
            ParamSpec("saturation", .number(0.0...3.0), "Rec.709 linear luminance saturation", group: "Color", step: 0.01),
            ParamSpec("hue", .number(-180.0...180.0), "Hue rotation in degrees (HDR-safe Rodrigues rotation)", group: "Color", step: 1.0, unbounded: true),
            ParamSpec("in_black", .number(0.0...1.0), "Input black point level", group: "Levels", step: 0.005),
            ParamSpec("in_white", .number(0.0...2.0), "Input white point level", group: "Levels", step: 0.005),
            ParamSpec("out_black", .number(0.0...1.0), "Output black point level", group: "Levels", step: 0.005),
            ParamSpec("out_white", .number(0.0...2.0), "Output white point level", group: "Levels", step: 0.005),
            ParamSpec("invert", .bool, "Invert RGB values", group: "Options"),
            ParamSpec("linear_hdr", .bool, "Convert sRGB <-> Linear HDR around grading math (preserves > 1.0 highlights)", group: "Options"),
            ParamSpec("clamp_output", .bool, "Clamp output RGB to 0...1 (leave off to preserve HDR bloom headroom)", group: "Options"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "brightness": .float(brightness)
        case "exposure": .float(exposure)
        case "contrast": .float(contrast)
        case "gamma": .float(gamma)
        case "saturation": .float(saturation)
        case "hue": .float(hueDeg)
        case "in_black": .float(inBlack)
        case "in_white": .float(inWhite)
        case "out_black": .float(outBlack)
        case "out_white": .float(outWhite)
        case "invert": .bool(invert)
        case "linear_hdr": .bool(linearHDR)
        case "clamp_output": .bool(clampOutput)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("brightness", .float(let v)) where v.isFinite: brightness = min(max(v, -4.0), 4.0)
        case ("exposure", .float(let v)) where v.isFinite: exposure = min(max(v, -12.0), 12.0)
        case ("contrast", .float(let v)) where v.isFinite: contrast = min(max(v, 0.0), 8.0)
        case ("gamma", .float(let v)) where v.isFinite: gamma = min(max(v, 0.05), 8.0)
        case ("saturation", .float(let v)) where v.isFinite: saturation = min(max(v, 0.0), 6.0)
        case ("hue", .float(let v)) where v.isFinite: hueDeg = v
        case ("in_black", .float(let v)) where v.isFinite: inBlack = min(max(v, -2.0), 2.0)
        case ("in_white", .float(let v)) where v.isFinite: inWhite = min(max(v, 0.001), 16.0)
        case ("out_black", .float(let v)) where v.isFinite: outBlack = min(max(v, -2.0), 2.0)
        case ("out_white", .float(let v)) where v.isFinite: outWhite = min(max(v, 0.0), 16.0)
        case ("invert", .bool(let b)): invert = b
        case ("linear_hdr", .bool(let b)): linearHDR = b
        case ("clamp_output", .bool(let b)): clampOutput = b
        default: return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputs["in"]
        let maskTex = inputs["mask"]
        let targetW = max(1, srcTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH, format: .rgba16Float)
        }
        guard let dst = outputTexture,
              let pso = pipeline,
              let fallbackBlack = fallbackBlackTex,
              let fallbackWhite = fallbackWhiteTex else { return }

        var u = LevelUniforms(
            brightness: Float(brightness),
            exposure: Float(exposure),
            contrast: Float(contrast),
            gamma: Float(max(gamma, 0.05)),
            saturation: Float(saturation),
            hueRad: Float(hueDeg * .pi / 180.0),
            inBlack: Float(inBlack),
            inWhite: Float(inWhite),
            outBlack: Float(outBlack),
            outWhite: Float(outWhite),
            invert: invert ? 1 : 0,
            linearHDR: linearHDR ? 1 : 0,
            clampOutput: clampOutput ? 1 : 0,
            hasSrc: srcTex != nil ? 1 : 0,
            hasMask: maskTex != nil ? 1 : 0
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaLevel.Pass"
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(srcTex ?? fallbackBlack, index: 0)
        enc.setFragmentTexture(maskTex ?? fallbackWhite, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<LevelUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LevelV {
        float4 position [[position]];
        float2 uv;
    };

    struct LevelUniforms {
        float brightness;
        float exposure;
        float contrast;
        float gamma;
        float saturation;
        float hueRad;
        float inBlack;
        float inWhite;
        float outBlack;
        float outWhite;
        int invert;
        int linearHDR;
        int clampOutput;
        int hasSrc;
        int hasMask;
        int pad0;
    };

    vertex LevelV levelVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        LevelV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    // HDR-preserving exact sRGB <-> Linear transfer (handles values > 1.0 and negatives without NaN/clipping)
    static inline float srgbToLin1(float x) {
        float a = abs(x);
        float y = (a <= 0.04045) ? (a / 12.92) : pow((a + 0.055) / 1.055, 2.4);
        return copysign(y, x);
    }

    static inline float linToSrgb1(float x) {
        float a = abs(x);
        float y = (a <= 0.0031308) ? (a * 12.92) : (1.055 * pow(a, 1.0 / 2.4) - 0.055);
        return copysign(y, x);
    }

    static inline float3 srgbToLinHDR(float3 c) {
        return float3(srgbToLin1(c.r), srgbToLin1(c.g), srgbToLin1(c.b));
    }

    static inline float3 linToSrgbHDR(float3 c) {
        return float3(linToSrgb1(c.r), linToSrgb1(c.g), linToSrgb1(c.b));
    }

    fragment float4 levelFS(
        LevelV in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> maskTex [[texture(1)]],
        constant LevelUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        if (u.hasSrc == 0) {
            return float4(0.0);
        }

        float4 src = srcTex.sample(s, in.uv);
        float alpha = clamp(src.a, 0.0, 1.0);
        float3 straight = alpha > 1e-5 ? (src.rgb / alpha) : src.rgb;

        float3 col = u.linearHDR != 0 ? srgbToLinHDR(straight) : straight;

        // 1. Input black/white levels remap (HDR-preserving above inWhite)
        float inSpan = max(u.inWhite - u.inBlack, 1e-5);
        col = (col - u.inBlack) / inSpan;

        // 2. Exposure (stops) + Brightness (linear lift)
        col = col * exp2(u.exposure) + u.brightness;

        // 3. Contrast pivoted at physical 18% linear middle grey (or 0.5 in direct mode)
        float pivot = u.linearHDR != 0 ? 0.18 : 0.5;
        col = (col - pivot) * u.contrast + pivot;

        // 4. Gamma (sign-preserving so negative/HDR values never produce NaN)
        float invGamma = 1.0 / max(u.gamma, 0.05);
        col = copysign(pow(max(abs(col), float3(0.0)), float3(invGamma)), col);

        // 5. Saturation using Rec.709 linear luminance
        float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
        col = mix(float3(luma), col, u.saturation);

        // 6. Hue rotation around neutral (1,1,1)/sqrt(3) axis (HDR-safe Rodrigues formula)
        if (abs(u.hueRad) > 1e-5) {
            const float3 k = float3(0.57735027);
            float cs = cos(u.hueRad);
            float sn = sin(u.hueRad);
            col = col * cs + cross(k, col) * sn + k * dot(k, col) * (1.0 - cs);
        }

        // 7. Output black/white levels + optional invert
        col = u.outBlack + col * (u.outWhite - u.outBlack);
        if (u.invert != 0) {
            col = 1.0 - col;
        }

        float3 graded = u.linearHDR != 0 ? linToSrgbHDR(col) : col;
        if (u.clampOutput != 0) {
            graded = clamp(graded, 0.0, 1.0);
        } else {
            graded = max(graded, float3(0.0));
        }

        float3 gradedPremul = graded * alpha;
        if (u.hasMask != 0) {
            float4 m = maskTex.sample(s, in.uv);
            float maskW = clamp(dot(m.rgb, float3(0.2126, 0.7152, 0.0722)) * max(m.a, 0.0), 0.0, 1.0);
            return float4(mix(src.rgb, gradedPremul, maskW), alpha);
        }
        return float4(gradedPremul, alpha);
    }
    """
}
