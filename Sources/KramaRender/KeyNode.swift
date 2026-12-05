import Foundation
import KramaCore
import Metal
import simd

/// 2D GPU **Key** node (`key`) in the Patchbay **Texture** category.
/// Supports illumination-invariant Rec.709 YCbCr **Chroma** keying (with despill) and
/// Rec.709 **Luma** keying, optional background compositing (`bg`), and matte inspection.
@MainActor
public final class KeyNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in", "bg"]

    public enum KeyMode: String, CaseIterable, Sendable {
        case chroma = "Chroma"
        case luma = "Luma"

        var shaderIndex: Float {
            switch self {
            case .chroma: 0
            case .luma: 1
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "mode": .string(KeyMode.chroma.rawValue),
        "key_color": .string("#00FF00"),
        "threshold": .float(0.25),
        "softness": .float(0.10),
        "spill": .float(0.5),
        "invert": .bool(false),
        "show_matte": .bool(false),
    ]

    private struct Uniforms {
        var keyColor: SIMD4<Float>
        var mode: Float
        var threshold: Float
        var softness: Float
        var spill: Float
        var invert: Float
        var showMatte: Float
        var hasBg: Float
        var pad: Float = 0
    }

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var bgTexture: MTLTexture?
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var mode: KeyMode = .chroma
    private var keyColor: RGBColor = RGBColor(r: 0, g: 1, b: 0, a: 1)
    private var threshold: Double = 0.25
    private var softness: Double = 0.10
    private var spill: Double = 0.5
    private var invert: Bool = false
    private var showMatte: Bool = false

    private var pipeline: MTLRenderPipelineState?

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = Self.makeTarget(device: context.device, width: defaultSize.width, height: defaultSize.height)
        self.pipeline = Self.makePipeline(device: context.device)
        updateStatusBadge()
    }

    public var needsRender: Bool { dirty }
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let nextIn = textures["in"]
        let nextBg = textures["bg"]
        guard nextIn !== inputTexture || nextBg !== bgTexture else { return }
        inputTexture = nextIn
        bgTexture = nextBg
        updateStatusBadge()
        dirty = true
    }

    private func updateStatusBadge() {
        if inputTexture == nil {
            statusBadge = "connect in"
        } else if showMatte {
            statusBadge = "\(mode.rawValue) Matte"
        } else {
            statusBadge = String(format: "%@ %.2f", mode.rawValue, threshold)
        }
    }

    private static func makeTarget(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget, .pixelFormatView]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    private static func makePipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct VOut {
            float4 pos [[position]];
            float2 uv;
        };

        struct KeyUniforms {
            float4 keyColor;
            float mode;
            float threshold;
            float softness;
            float spill;
            float invert;
            float showMatte;
            float hasBg;
            float pad;
        };

        vertex VOut keyVert(uint vid [[vertex_id]]) {
            float2 pos[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            VOut o;
            o.pos = float4(pos[vid], 0, 1);
            o.uv = float2((pos[vid].x + 1.0) * 0.5, (1.0 - pos[vid].y) * 0.5);
            return o;
        }

        static inline float2 rgbToCbCr(float3 c) {
            // Rec.709 Cb/Cr chroma coordinates
            float cb = -0.1146 * c.r - 0.3854 * c.g + 0.5000 * c.b;
            float cr =  0.5000 * c.r - 0.4542 * c.g - 0.0458 * c.b;
            return float2(cb, cr);
        }

        fragment float4 keyFrag(
            VOut in [[stage_in]],
            texture2d<float> srcTex [[texture(0)]],
            texture2d<float> bgTex [[texture(1)]],
            constant KeyUniforms& u [[buffer(0)]]
        ) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 raw = srcTex.sample(s, in.uv);
            float3 rgb = raw.a > 1e-4 ? (raw.rgb / raw.a) : raw.rgb;
            float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
            float soft = max(u.softness, 1e-4);

            float matte;
            if (u.mode < 0.5) {
                // Chroma key in Rec.709 CbCr plane
                float2 cSrc = rgbToCbCr(rgb);
                float2 cKey = rgbToCbCr(u.keyColor.rgb);
                float dist = length(cSrc - cKey);
                matte = smoothstep(u.threshold, u.threshold + soft, dist);

                // Spill suppression along key chroma direction
                if (u.spill > 1e-4) {
                    float keyLen = max(length(cKey), 1e-4);
                    float2 keyDir = cKey / keyLen;
                    float proj = max(0.0, dot(cSrc, keyDir));
                    float nearKey = clamp(1.0 - dist / max(u.threshold + soft + 0.2, 0.25), 0.0, 1.0);
                    float despill = clamp(u.spill * nearKey * (proj / keyLen), 0.0, 1.0);
                    rgb = mix(rgb, float3(luma), despill);
                }
            } else {
                // Luma key (removes darks below threshold; invert removes brights)
                matte = smoothstep(u.threshold, u.threshold + soft, luma);
            }

            if (u.invert > 0.5) {
                matte = 1.0 - matte;
            }

            float outA = clamp(raw.a * matte, 0.0, 1.0);
            if (u.showMatte > 0.5) {
                return float4(float3(outA), 1.0);
            }

            if (u.hasBg > 0.5) {
                float4 bg = bgTex.sample(s, in.uv);
                float3 compRgb = rgb * outA + bg.rgb * (1.0 - outA);
                float compA = outA + bg.a * (1.0 - outA);
                return float4(compRgb, compA);
            }
            return float4(rgb * outA, outA);
        }
        """
        guard let lib = try? device.makeLibrary(source: source, options: nil),
              let vf = lib.makeFunction(name: "keyVert"),
              let ff = lib.makeFunction(name: "keyFrag") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("mode", .choice(KeyMode.allCases.map(\.rawValue)), "Chroma (color screen) or Luma (luminance) keying", group: "Key"),
            ParamSpec("key_color", .color, "target screen color to remove in Chroma mode", group: "Key"),
            ParamSpec("threshold", .number(0.0...1.0), "key cutoff distance (Chroma) or luminance level (Luma)", group: "Key", step: 0.005),
            ParamSpec("softness", .number(0.0...1.0), "matte edge feather width", group: "Key", step: 0.005),
            ParamSpec("spill", .number(0.0...1.0), "Chroma spill suppression on fringe pixels", group: "Key", step: 0.01),
            ParamSpec("invert", .bool, "invert matte (keep keyed area; in Luma mode keys brights instead of darks)", group: "Key"),
            ParamSpec("show_matte", .bool, "view grayscale alpha matte for dialing threshold and softness", group: "Key"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(mode.rawValue)
        case "key_color": .string(keyColor.hex)
        case "threshold": .float(threshold)
        case "softness": .float(softness)
        case "spill": .float(spill)
        case "invert": .bool(invert)
        case "show_matte": .bool(showMatte)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)):
            guard let next = KeyMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            mode = next
        case ("key_color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            keyColor = c
        case ("threshold", .float(let v)) where v.isFinite:
            threshold = min(max(v, 0.0), 1.5)
        case ("softness", .float(let v)) where v.isFinite:
            softness = min(max(v, 0.0), 1.0)
        case ("spill", .float(let v)) where v.isFinite:
            spill = min(max(v, 0.0), 1.0)
        case ("invert", .bool(let b)):
            invert = b
        case ("show_matte", .bool(let b)):
            showMatte = b
        default:
            return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputTexture
        let targetW = max(1, srcTex?.width ?? bgTexture?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? bgTexture?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = Self.makeTarget(device: context.device, width: targetW, height: targetH)
        }
        guard let dst = outputTexture else { return }

        guard let src = srcTex, let pipe = pipeline else {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = dst
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                enc.endEncoding()
            }
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentTexture(bgTexture ?? src, index: 1)
        var u = Uniforms(
            keyColor: SIMD4<Float>(Float(keyColor.r), Float(keyColor.g), Float(keyColor.b), Float(keyColor.a)),
            mode: mode.shaderIndex,
            threshold: Float(threshold),
            softness: Float(softness),
            spill: Float(spill),
            invert: invert ? 1.0 : 0.0,
            showMatte: showMatte ? 1.0 : 0.0,
            hasBg: bgTexture != nil ? 1.0 : 0.0
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
