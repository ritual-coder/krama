import Foundation
import KramaCore
import Metal
import simd

/// GPU **Jump Flood Outline & Toon Edge** node (`outline`): computes an exact Euclidean
/// distance field via multi-pass Jump Flood Algorithm (JFA) for crisp silhouettes and smooth
/// neon glow of any thickness (1–64 px) in `O(log N)` passes, plus optional depth-buffer
/// toon crease lines when `render3d:depth` is wired into `depth`.
@MainActor
public final class OutlineNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in", "depth"]

    public enum Style: String, CaseIterable, Sendable {
        case silhouetteGlow = "Silhouette Glow"
        case crispOutline = "Crisp Outline"
        case toonAndSilhouette = "Toon + Silhouette"
        case outlineOnly = "Outline Only"
    }

    public enum MaskSource: String, CaseIterable, Sendable {
        case depth = "Depth (Auto)"
        case luma = "Luma"
        case alpha = "Alpha"
        case edgeDiff = "Background Diff"
    }

    public static let defaultParams: [String: ParamValue] = [
        "style": .string(Style.silhouetteGlow.rawValue),
        "mask_source": .string(MaskSource.depth.rawValue),
        "width": .float(10.0),
        "glow_falloff": .float(1.8),
        "glow_intensity": .float(1.25),
        "outline_color": .string("#00E5FFFF"),
        "toon_edges": .bool(true),
        "toon_strength": .float(0.85),
        "depth_sensitivity": .float(12.0),
        "toon_color": .string("#090B10FF"),
        "threshold": .float(0.08),
        "invert_mask": .bool(false),
        "mix": .float(1.0),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String? = "Outline · JFA"

    private let context: RenderContext
    private let seedPSO: MTLRenderPipelineState?
    private let stepPSO: MTLRenderPipelineState?
    private let compositePSO: MTLRenderPipelineState?
    private let fallbackBlackTex: MTLTexture?

    private var jfaPing: MTLTexture?
    private var jfaPong: MTLTexture?
    private var jfaSize = (width: 0, height: 0)

    private var inputTex: MTLTexture?
    private var depthTex: MTLTexture?
    private var dirty = true

    // Parameters
    private var style: Style = .silhouetteGlow
    private var maskSource: MaskSource = .depth
    private var widthPx: Double = 10.0
    private var glowFalloff: Double = 1.8
    private var glowIntensity: Double = 1.25
    private var outlineColorHex: String = "#00E5FFFF"
    private var toonEdges: Bool = true
    private var toonStrength: Double = 0.85
    private var depthSensitivity: Double = 12.0
    private var toonColorHex: String = "#090B10FF"
    private var threshold: Double = 0.08
    private var invertMask: Bool = false
    private var mixAmount: Double = 1.0

    private struct SeedUniforms {
        var maskMode: UInt32     // 0 = depth, 1 = luma, 2 = alpha, 3 = bgDiff
        var hasDepth: UInt32
        var threshold: Float
        var invertMask: UInt32
    }

    private struct StepUniforms {
        var stepSize: Int32
        var width: Int32
        var height: Int32
        var pad: Int32 = 0
    }

    private struct CompositeUniforms {
        var outlineColor: SIMD4<Float>
        var toonColor: SIMD4<Float>
        var params0: SIMD4<Float>      // x = widthPx, y = glowFalloff, z = glowIntensity, w = mix
        var params1: SIMD4<Float>      // x = toonStrength, y = depthSensitivity, z = texW, w = texH
        var flags: SIMD4<UInt32>       // x = style (0..3), y = toonEdges, z = hasDepth, w = 0
    }

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil)
        func makePSO(fragment: String, format: MTLPixelFormat) -> MTLRenderPipelineState? {
            guard let lib,
                  let vs = lib.makeFunction(name: "jfaVS"),
                  let fs = lib.makeFunction(name: fragment) else { return nil }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vs
            d.fragmentFunction = fs
            d.colorAttachments[0].pixelFormat = format
            return try? context.device.makeRenderPipelineState(descriptor: d)
        }
        self.seedPSO = makePSO(fragment: "jfaSeedFS", format: .rg32Float)
        self.stepPSO = makePSO(fragment: "jfaStepFS", format: .rg32Float)
        self.compositePSO = makePSO(fragment: "jfaCompositeFS", format: RenderContext.pixelFormat)

        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: RenderContext.pixelFormat, width: 1, height: 1, mipmapped: false)
        bd.usage = [.shaderRead]
        bd.storageMode = .shared
        let black = context.device.makeTexture(descriptor: bd)
        var zero: [UInt8] = [0, 0, 0, 0]
        black?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
        self.fallbackBlackTex = black
        self.outputTexture = try? context.makeTarget(width: 1280, height: 720)
        updateStatusBadge()
    }

    public var needsRender: Bool { dirty }

    public func markDirty() { dirty = true }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let nextIn = textures["in"]
        let nextDepth = textures["depth"]
        if nextIn !== inputTex || nextDepth !== depthTex {
            inputTex = nextIn
            depthTex = nextDepth
            dirty = true
            updateStatusBadge()
        }
    }

    private func updateStatusBadge() {
        let w = Int(widthPx.rounded())
        statusBadge = "Outline · \(style.rawValue) · \(w)px"
    }

    private func ensureTargets(width: Int, height: Int) {
        let w = max(16, width), h = max(16, height)
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        if jfaSize.width != w || jfaSize.height != h {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            jfaPing = context.device.makeTexture(descriptor: desc)
            jfaPong = context.device.makeTexture(descriptor: desc)
            jfaSize = (w, h)
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        guard let src = inputTex ?? fallbackBlackTex else { return }
        let w = max(64, inputTex?.width ?? 1280)
        let h = max(64, inputTex?.height ?? 720)
        ensureTargets(width: w, height: h)
        guard let dst = outputTexture,
              let ping = jfaPing,
              let pong = jfaPong,
              let seedPSO, let stepPSO, let compositePSO else { return }

        let dTex = depthTex ?? fallbackBlackTex!
        let hasDepthFlag: UInt32 = depthTex != nil ? 1 : 0
        let resolvedMaskMode: UInt32 = {
            switch maskSource {
            case .depth: return depthTex != nil ? 0 : 3
            case .luma: return 1
            case .alpha: return 2
            case .edgeDiff: return 3
            }
        }()

        // Pass 1: Seed JFA coordinates inside object silhouette
        do {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = ping
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                var u = SeedUniforms(
                    maskMode: resolvedMaskMode,
                    hasDepth: hasDepthFlag,
                    threshold: Float(threshold),
                    invertMask: invertMask ? 1 : 0
                )
                enc.setRenderPipelineState(seedPSO)
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentTexture(dTex, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<SeedUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }

        // Pass 2..K: Jump Flood steps (largest power of two >= widthPx down to 1)
        let targetRad = max(1, Int(ceil(widthPx * (style == .silhouetteGlow ? 2.0 : 1.1))))
        var step = 1
        while step < targetRad { step <<= 1 }
        var readTex = ping
        var writeTex = pong

        while step >= 1 {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = writeTex
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                var u = StepUniforms(stepSize: Int32(step), width: Int32(w), height: Int32(h))
                enc.setRenderPipelineState(stepPSO)
                enc.setFragmentTexture(readTex, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<StepUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
            swap(&readTex, &writeTex)
            step >>= 1
        }

        // Final Composite Pass: Distance-field silhouette outline/glow + Sobel depth/luma toon creases
        do {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dst
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                let oc = RGBColor(hex: outlineColorHex) ?? RGBColor(r: 0, g: 0.9, b: 1, a: 1)
                let tc = RGBColor(hex: toonColorHex) ?? RGBColor(r: 0.04, g: 0.05, b: 0.07, a: 1)
                let styleIdx: UInt32 = switch style {
                case .silhouetteGlow: 0
                case .crispOutline: 1
                case .toonAndSilhouette: 2
                case .outlineOnly: 3
                }
                var u = CompositeUniforms(
                    outlineColor: SIMD4(Float(oc.r), Float(oc.g), Float(oc.b), Float(oc.a)),
                    toonColor: SIMD4(Float(tc.r), Float(tc.g), Float(tc.b), Float(tc.a)),
                    params0: SIMD4(Float(widthPx), Float(glowFalloff), Float(glowIntensity), Float(mixAmount)),
                    params1: SIMD4(Float(toonStrength), Float(depthSensitivity), Float(w), Float(h)),
                    flags: SIMD4(styleIdx, toonEdges ? 1 : 0, hasDepthFlag, 0)
                )
                enc.setRenderPipelineState(compositePSO)
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentTexture(readTex, index: 1)
                enc.setFragmentTexture(dTex, index: 2)
                enc.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("style", .choice(Style.allCases.map(\.rawValue)), "Jump Flood output style: Silhouette Glow, Crisp Outline, Toon + Silhouette, or Outline Only", group: "Outline"),
            ParamSpec("mask_source", .choice(MaskSource.allCases.map(\.rawValue)), "How foreground silhouette is detected (Auto uses wired depth or corner background diff)", group: "Outline"),
            ParamSpec("width", .number(1.0...64.0), "Outline / silhouette glow thickness in pixels (JFA exact distance)", group: "Outline", step: 0.5),
            ParamSpec("glow_falloff", .number(0.3...6.0), "Silhouette glow exponential falloff sharpness", group: "Outline", step: 0.05),
            ParamSpec("glow_intensity", .number(0.0...4.0), "Outline / glow brightness multiplier", group: "Outline", step: 0.05),
            ParamSpec("outline_color", .color, "Silhouette outline & glow color", group: "Outline"),
            ParamSpec("threshold", .number(0.005...0.95), "Silhouette mask cutoff threshold", group: "Outline", step: 0.005),
            ParamSpec("invert_mask", .bool, "Invert foreground/background silhouette mask", group: "Outline"),
            ParamSpec("toon_edges", .bool, "Draw interior toon/crease lines from depth or luminance gradients", group: "Toon"),
            ParamSpec("toon_strength", .number(0.0...2.0), "Interior toon crease edge opacity", group: "Toon", step: 0.02),
            ParamSpec("depth_sensitivity", .number(1.0...40.0), "Toon edge gradient sensitivity", group: "Toon", step: 0.5),
            ParamSpec("toon_color", .color, "Interior toon crease line color", group: "Toon"),
            ParamSpec("mix", .number(0.0...1.0), "Dry/wet blend with original input", group: "Output", step: 0.01),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "style": .string(style.rawValue)
        case "mask_source": .string(maskSource.rawValue)
        case "width": .float(widthPx)
        case "glow_falloff": .float(glowFalloff)
        case "glow_intensity": .float(glowIntensity)
        case "outline_color": .string(outlineColorHex)
        case "toon_edges": .bool(toonEdges)
        case "toon_strength": .float(toonStrength)
        case "depth_sensitivity": .float(depthSensitivity)
        case "toon_color": .string(toonColorHex)
        case "threshold": .float(threshold)
        case "invert_mask": .bool(invertMask)
        case "mix": .float(mixAmount)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("style", .string(let s)):
            if let st = Style.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { style = st } else { return }
        case ("mask_source", .string(let s)):
            if let m = MaskSource.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) { maskSource = m } else { return }
        case ("width", .float(let v)): widthPx = min(max(v, 1.0), 64.0)
        case ("glow_falloff", .float(let v)): glowFalloff = min(max(v, 0.3), 6.0)
        case ("glow_intensity", .float(let v)): glowIntensity = min(max(v, 0.0), 4.0)
        case ("outline_color", .string(let s)): if let c = RGBColor(hex: s) { outlineColorHex = c.hex }
        case ("toon_edges", .bool(let b)): toonEdges = b
        case ("toon_strength", .float(let v)): toonStrength = min(max(v, 0.0), 2.0)
        case ("depth_sensitivity", .float(let v)): depthSensitivity = min(max(v, 1.0), 40.0)
        case ("toon_color", .string(let s)): if let c = RGBColor(hex: s) { toonColorHex = c.hex }
        case ("threshold", .float(let v)): threshold = min(max(v, 0.005), 0.95)
        case ("invert_mask", .bool(let b)): invertMask = b
        case ("mix", .float(let v)): mixAmount = min(max(v, 0.0), 1.0)
        default: return
        }
        dirty = true
        updateStatusBadge()
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VSOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VSOut jfaVS(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3]  = { float2(0.0, 1.0),   float2(2.0, 1.0),  float2(0.0, -1.0) };
        VSOut o;
        o.position = float4(pos[vid], 0.0, 1.0);
        o.uv = uv[vid];
        return o;
    }

    struct SeedUniforms {
        uint maskMode;
        uint hasDepth;
        float threshold;
        uint invertMask;
    };

    fragment float2 jfaSeedFS(
        VSOut in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> depthTex [[texture(1)]],
        constant SeedUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 c = srcTex.sample(s, in.uv);
        bool inside = false;
        if (u.maskMode == 0u && u.hasDepth != 0u) {
            float d = depthTex.sample(s, in.uv).r;
            // Render3D depth visualization maps near -> bright, far/sky -> dark (or raw depth < 0.999)
            float cornerD = depthTex.sample(s, float2(0.004, 0.004)).r;
            inside = abs(d - cornerD) > max(u.threshold * 0.25, 0.004);
        } else if (u.maskMode == 1u) {
            float luma = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
            inside = luma > u.threshold;
        } else if (u.maskMode == 2u) {
            inside = c.a > u.threshold;
        } else {
            float3 bg = srcTex.sample(s, float2(0.004, 0.004)).rgb;
            inside = length(c.rgb - bg) > u.threshold;
        }
        if (u.invertMask != 0u) inside = !inside;
        if (inside) {
            return in.position.xy;
        }
        return float2(-1.0, -1.0);
    }

    struct StepUniforms {
        int stepSize;
        int width;
        int height;
        int pad;
    };

    fragment float2 jfaStepFS(
        VSOut in [[stage_in]],
        texture2d<float> prevTex [[texture(0)]],
        constant StepUniforms& u [[buffer(0)]]
    ) {
        int2 coord = int2(in.position.xy);
        float2 bestSeed = float2(-1.0, -1.0);
        float bestDistSq = 1e20;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 sc = clamp(coord + int2(dx, dy) * u.stepSize, int2(0, 0), int2(u.width - 1, u.height - 1));
                float2 seed = prevTex.read(uint2(sc)).xy;
                if (seed.x >= 0.0) {
                    float2 diff = seed - in.position.xy;
                    float d2 = dot(diff, diff);
                    if (d2 < bestDistSq) {
                        bestDistSq = d2;
                        bestSeed = seed;
                    }
                }
            }
        }
        return bestSeed;
    }

    struct CompositeUniforms {
        float4 outlineColor;
        float4 toonColor;
        float4 params0; // x = widthPx, y = glowFalloff, z = glowIntensity, w = mix
        float4 params1; // x = toonStrength, y = depthSensitivity, z = texW, w = texH
        uint4 flags;    // x = style (0..3), y = toonEdges, z = hasDepth
    };

    fragment float4 jfaCompositeFS(
        VSOut in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> jfaTex [[texture(1)]],
        texture2d<float> depthTex [[texture(2)]],
        constant CompositeUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 src = srcTex.sample(s, in.uv);
        int2 coord = clamp(int2(in.position.xy), int2(0), int2(int(u.params1.z) - 1, int(u.params1.w) - 1));
        float2 seed = jfaTex.read(uint2(coord)).xy;

        float dist = (seed.x >= 0.0) ? length(seed - in.position.xy) : 1e5;
        bool isOutside = dist > 0.5;
        float widthPx = max(u.params0.x, 1.0);
        float falloff = max(u.params0.y, 0.2);
        float gain = u.params0.z;

        float outlineFactor = 0.0;
        if (isOutside) {
            if (u.flags.x == 1u) {
                // Crisp Outline
                outlineFactor = 1.0 - smoothstep(max(0.5, widthPx - 1.2), widthPx + 0.8, dist);
            } else if (u.flags.x == 0u || u.flags.x == 2u) {
                // Smooth JFA Silhouette Glow + core edge
                float normD = clamp((dist - 0.5) / (widthPx * 1.8), 0.0, 1.0);
                float core = 1.0 - smoothstep(0.5, max(1.5, widthPx * 0.35), dist);
                float glow = pow(1.0 - normD, falloff);
                outlineFactor = clamp(max(core, glow * 0.9), 0.0, 1.0);
            } else {
                // Outline Only (bright band)
                float normD = clamp((dist - 0.5) / max(1.0, widthPx), 0.0, 1.0);
                outlineFactor = pow(1.0 - normD, max(0.5, falloff * 0.75));
            }
        }

        // Optional Sobel interior toon crease edges (from depth or luminance)
        float toonEdge = 0.0;
        if (u.flags.y != 0u && !isOutside) {
            float2 px = float2(1.0 / max(u.params1.z, 1.0), 1.0 / max(u.params1.w, 1.0));
            float sens = u.params1.y;
            if (u.flags.z != 0u) {
                float dL = depthTex.sample(s, in.uv + float2(-px.x, 0.0)).r;
                float dR = depthTex.sample(s, in.uv + float2( px.x, 0.0)).r;
                float dU = depthTex.sample(s, in.uv + float2(0.0, -px.y)).r;
                float dD = depthTex.sample(s, in.uv + float2(0.0,  px.y)).r;
                float grad = length(float2(dR - dL, dD - dU)) * sens;
                toonEdge = smoothstep(0.12, 0.45, grad);
            } else {
                float3 lumaW = float3(0.2126, 0.7152, 0.0722);
                float lL = dot(srcTex.sample(s, in.uv + float2(-px.x, 0.0)).rgb, lumaW);
                float lR = dot(srcTex.sample(s, in.uv + float2( px.x, 0.0)).rgb, lumaW);
                float lU = dot(srcTex.sample(s, in.uv + float2(0.0, -px.y)).rgb, lumaW);
                float lD = dot(srcTex.sample(s, in.uv + float2(0.0,  px.y)).rgb, lumaW);
                float grad = length(float2(lR - lL, lD - lU)) * (sens * 0.35);
                toonEdge = smoothstep(0.18, 0.55, grad);
            }
        }

        float3 outRGB = src.rgb;
        if (u.flags.x == 2u && !isOutside) {
            // Subtle 4-band cel posterization in Toon + Silhouette mode
            outRGB = floor(outRGB * 4.5 + 0.25) / 4.5;
        }
        if (toonEdge > 0.001) {
            outRGB = mix(outRGB, u.toonColor.rgb, clamp(toonEdge * u.params1.x, 0.0, 1.0));
        }

        if (u.flags.x == 3u) {
            // Outline Only mode
            float3 glowCol = u.outlineColor.rgb * outlineFactor * gain;
            float3 creaseCol = u.outlineColor.rgb * toonEdge * u.params1.x;
            outRGB = clamp(glowCol + creaseCol, 0.0, 1.0);
        } else if (u.flags.x == 1u) {
            // Crisp Outline
            outRGB = mix(outRGB, u.outlineColor.rgb * gain, clamp(outlineFactor, 0.0, 1.0));
        } else {
            // Silhouette Glow / Toon + Silhouette (additive neon glow over background)
            outRGB = outRGB + u.outlineColor.rgb * (outlineFactor * gain);
        }

        float3 finalRGB = mix(src.rgb, outRGB, clamp(u.params0.w, 0.0, 1.0));
        return float4(finalRGB, max(src.a, outlineFactor));
    }
    """
}
