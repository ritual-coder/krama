import Foundation
import KramaCore
import Metal

/// GPU Texture masking / matte compositing node in the Patchbay **Texture** category.
/// Inputs: `source` (required), `mask` (required), `background` (optional — transparent when disconnected).
@MainActor
public final class MaskNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["source", "mask", "background"]

    public enum MaskChannel: String, CaseIterable, Sendable {
        case luminance = "Luminance"
        case alpha = "Alpha"
        case r = "R"
        case g = "G"
        case b = "B"
    }

    public static let defaultParams: [String: ParamValue] = [
        "channel": .string(MaskChannel.luminance.rawValue),
        "invert": .bool(false),
        "low_clip": .float(0.0),
        "high_clip": .float(1.0),
        "gamma": .float(1.0),
        "opacity": .float(1.0),
        "premultiply": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var dirty = true
    private var defaultSize = (width: 1280, height: 720)

    private var channel: MaskChannel = .luminance
    private var invert: Bool = false
    private var lowClip: Double = 0.0
    private var highClip: Double = 1.0
    private var gamma: Double = 1.0
    private var opacity: Double = 1.0
    private var premultiply: Bool = false

    private struct MaskUniforms {
        var channel: Int32
        var invert: Int32
        var lowClip: Float
        var highClip: Float
        var gamma: Float
        var opacity: Float
        var premultiply: Int32
        var hasSource: Int32
        var hasMask: Int32
        var hasBackground: Int32
        var pad0: Int32 = 0
        var pad1: Int32 = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "maskVS"),
              let fs = lib.makeFunction(name: "maskFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var fallbackClearTex: MTLTexture? = {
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
        self.outputTexture = try? context.makeTarget(width: defaultSize.width, height: defaultSize.height)
    }

    public var needsRender: Bool { dirty }

    public var outputAlphaMode: OutputAlphaMode {
        (inputs["background"] == nil && !premultiply) ? .straight : .premultiplied
    }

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
            ParamSpec("channel", .choice(MaskChannel.allCases.map(\.rawValue)),
                      "Mask matte channel: Luminance, Alpha, R, G, or B", group: "Mask"),
            ParamSpec("invert", .bool, "Invert the extracted mask matte", group: "Mask"),
            ParamSpec("low_clip", .number(0.0...1.0), "Remap matte values below this to 0.0 (crush dark noise)", group: "Mask", step: 0.005),
            ParamSpec("high_clip", .number(0.0...1.0), "Remap matte values above this to 1.0 (harden soft edges)", group: "Mask", step: 0.005),
            ParamSpec("gamma", .number(0.1...4.0), "Midtone falloff curve of soft/feathered masks (0.1 to 4.0)", group: "Mask", step: 0.01),
            ParamSpec("opacity", .number(0.0...1.0), "Blend between unmasked Source (0.0) and fully masked result (1.0)", group: "Mask", step: 0.005),
            ParamSpec("premultiply", .bool, "Multiply Source RGB by final mask alpha for clean downstream compositing", group: "Mask"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "channel": .string(channel.rawValue)
        case "invert": .bool(invert)
        case "low_clip": .float(lowClip)
        case "high_clip": .float(highClip)
        case "gamma": .float(gamma)
        case "opacity": .float(opacity)
        case "premultiply": .bool(premultiply)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("channel", .string(let s)):
            if let ch = MaskChannel.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                channel = ch
            }
        case ("invert", .bool(let b)):
            invert = b
        case ("low_clip", .float(let v)):
            lowClip = min(max(v, 0.0), 1.0)
        case ("high_clip", .float(let v)):
            highClip = min(max(v, 0.0), 1.0)
        case ("gamma", .float(let v)):
            gamma = min(max(v, 0.1), 4.0)
        case ("opacity", .float(let v)):
            opacity = min(max(v, 0.0), 1.0)
        case ("premultiply", .bool(let b)):
            premultiply = b
        default:
            return
        }
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputs["source"]
        let maskTex = inputs["mask"]
        let bgTex = inputs["background"]

        let targetW = max(1, srcTex?.width ?? maskTex?.width ?? bgTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? maskTex?.height ?? bgTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH)
        }
        guard let dst = outputTexture, let pso = pipeline else { return }

        if srcTex == nil && maskTex == nil {
            statusBadge = "connect source & mask"
        } else if srcTex == nil {
            statusBadge = "missing source"
        } else if maskTex == nil {
            statusBadge = "missing mask"
        } else {
            statusBadge = channel.rawValue
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let chIdx: Int32 = switch channel {
        case .luminance: 0
        case .alpha: 1
        case .r: 2
        case .g: 3
        case .b: 4
        }

        var u = MaskUniforms(
            channel: chIdx,
            invert: invert ? 1 : 0,
            lowClip: Float(lowClip),
            highClip: Float(highClip),
            gamma: Float(gamma),
            opacity: Float(opacity),
            premultiply: premultiply ? 1 : 0,
            hasSource: srcTex != nil ? 1 : 0,
            hasMask: maskTex != nil ? 1 : 0,
            hasBackground: bgTex != nil ? 1 : 0
        )

        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(srcTex ?? fallbackClearTex, index: 0)
        enc.setFragmentTexture(maskTex ?? fallbackWhiteTex, index: 1)
        enc.setFragmentTexture(bgTex ?? fallbackClearTex, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<MaskUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskV {
        float4 position [[position]];
        float2 uv;
    };

    struct MaskUniforms {
        int channel;
        int invert;
        float lowClip;
        float highClip;
        float gamma;
        float opacity;
        int premultiply;
        int hasSource;
        int hasMask;
        int hasBackground;
        int pad0;
        int pad1;
    };

    vertex MaskV maskVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        MaskV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment float4 maskFS(
        MaskV in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> maskTex [[texture(1)]],
        texture2d<float> bgTex [[texture(2)]],
        constant MaskUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 src = u.hasSource != 0 ? srcTex.sample(s, in.uv) : float4(0.0);
        float4 mSample = u.hasMask != 0 ? maskTex.sample(s, in.uv) : float4(1.0);
        float4 bg = u.hasBackground != 0 ? bgTex.sample(s, in.uv) : float4(0.0);

        float m = 1.0;
        if (u.channel == 0) {
            m = dot(mSample.rgb, float3(0.2126, 0.7152, 0.0722));
        } else if (u.channel == 1) {
            m = mSample.a;
        } else if (u.channel == 2) {
            m = mSample.r;
        } else if (u.channel == 3) {
            m = mSample.g;
        } else {
            m = mSample.b;
        }

        // Low / High clip matte remapping
        float span = u.highClip - u.lowClip;
        if (span > 1e-5) {
            m = clamp((m - u.lowClip) / span, 0.0, 1.0);
        } else {
            m = step(u.lowClip, m);
        }

        // Gamma curve for soft/feathered falloff
        m = pow(clamp(m, 0.0, 1.0), 1.0 / max(u.gamma, 0.05));

        if (u.invert != 0) {
            m = 1.0 - m;
        }

        // Blend between unmasked Source (opacity = 0) and masked matte (opacity = 1)
        float effMask = mix(1.0, m, clamp(u.opacity, 0.0, 1.0));

        // Straight source RGB for clean masking
        float3 srcRGB = src.a > 1e-5 ? (src.rgb / src.a) : src.rgb;
        float maskedAlpha = src.a * effMask;

        if (u.hasBackground != 0) {
            // Porter-Duff source-over composite masked source over background
            float4 fgPremul = float4(srcRGB * maskedAlpha, maskedAlpha);
            return fgPremul + bg * (1.0 - maskedAlpha);
        } else {
            if (u.premultiply != 0) {
                return float4(srcRGB * maskedAlpha, maskedAlpha);
            } else {
                return float4(srcRGB, maskedAlpha);
            }
        }
    }
    """
}
