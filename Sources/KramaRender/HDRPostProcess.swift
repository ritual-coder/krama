import Foundation
import Metal
import simd

/// Final HDR-to-display tone mapping curve applied after bloom and exposure.
public enum KramaTonemapMode: String, CaseIterable, Sendable {
    case aces = "ACES"
    case agx = "AgX"
    case none = "None"

    public static func parse(_ raw: String) -> KramaTonemapMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agx":
            return .agx
        case "none", "linear":
            return .none
        default:
            // Maps "aces", plus legacy workspace strings ("filmic", "uncharted2", "reinhard")
            return .aces
        }
    }

    public var shaderMode: UInt32 {
        switch self {
        case .aces: 0
        case .agx: 1
        case .none: 2
        }
    }
}

/// Configuration for `HDRPostProcess`: runs on linear HDR `rgba16Float` buffers and writes
/// the final tone-mapped, gamma-encoded 8-bit image.
public struct HDRPostProcessSettings: Sendable, Equatable {
    public var tonemapMode: KramaTonemapMode
    public var exposure: Float
    public var bloomEnabled: Bool
    public var bloomIntensity: Float
    public var bloomThreshold: Float
    public var bloomRadius: Float
    public var bypass: Bool

    public init(
        tonemapMode: KramaTonemapMode = .aces,
        exposure: Float = 1.0,
        bloomEnabled: Bool = true,
        bloomIntensity: Float = 0.25,
        bloomThreshold: Float = 1.0,
        bloomRadius: Float = 1.0,
        bypass: Bool = false
    ) {
        self.tonemapMode = tonemapMode
        self.exposure = exposure
        self.bloomEnabled = bloomEnabled
        self.bloomIntensity = bloomIntensity
        self.bloomThreshold = bloomThreshold
        self.bloomRadius = bloomRadius
        self.bypass = bypass
    }
}

/// Jimenez (SIGGRAPH 2014) physically-based HDR bloom + ACES / Three.js AgX tone mapping
/// + IEC 61966-2-1 linear-to-sRGB output converter.
///
/// Strict execution order:
/// 1. Operate on linear HDR `rgba16Float` scene output.
/// 2. Compute multi-mip Jimenez bloom in `rgba16Float` before tone mapping.
/// 3. Add bloom to HDR scene radiance, scale by exposure, and tone map (`ACES` / `AgX` / `None`).
/// 4. Convert linear `[0, 1]` to 8-bit sRGB only when writing the final `bgra8Unorm` target.
@MainActor
public final class HDRPostProcess {
    private let device: MTLDevice
    private let downsamplePrefilterPSO: MTLRenderPipelineState?
    private let downsamplePSO: MTLRenderPipelineState?
    private let upsamplePSO: MTLRenderPipelineState?
    private let compositePSO: MTLRenderPipelineState?
    private let fallbackBlackTex: MTLTexture?

    private var bloomMips: [MTLTexture] = []
    private var cachedSourceWidth = 0
    private var cachedSourceHeight = 0

    private struct BloomPassUniforms {
        var texelSize: SIMD2<Float>
        var threshold: Float
        var knee: Float
        var radius: Float
        var pad0: Float = 0
    }

    private struct CompositeUniforms {
        var mode: UInt32          // 0 = ACES, 1 = AgX, 2 = None, 3 = Bypass (non-lit debug pass)
        var exposure: Float
        var bloomGain: Float
        var pad0: Float = 0
    }

    public init(device: MTLDevice) {
        self.device = device
        let lib: MTLLibrary?
        do {
            lib = try device.makeLibrary(source: Self.metalSource, options: nil)
        } catch {
            fputs("[Krama HDRPostProcess] Metal shader compilation failed: \(error)\n", stderr)
            lib = nil
        }

        func makePSO(fragment: String, format: MTLPixelFormat, additive: Bool) -> MTLRenderPipelineState? {
            guard let lib,
                  let vs = lib.makeFunction(name: "hdrVS"),
                  let fs = lib.makeFunction(name: fragment) else { return nil }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vs
            d.fragmentFunction = fs
            d.colorAttachments[0].pixelFormat = format
            if additive {
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].rgbBlendOperation = .add
                d.colorAttachments[0].sourceRGBBlendFactor = .one
                d.colorAttachments[0].destinationRGBBlendFactor = .one
                d.colorAttachments[0].alphaBlendOperation = .add
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationAlphaBlendFactor = .one
            }
            do {
                return try device.makeRenderPipelineState(descriptor: d)
            } catch {
                fputs("[Krama HDRPostProcess] PSO build failed (\(fragment)): \(error)\n", stderr)
                return nil
            }
        }

        self.downsamplePrefilterPSO = makePSO(fragment: "bloomDownsamplePrefilterFS", format: .rgba16Float, additive: false)
        self.downsamplePSO = makePSO(fragment: "bloomDownsampleFS", format: .rgba16Float, additive: false)
        self.upsamplePSO = makePSO(fragment: "bloomUpsampleFS", format: .rgba16Float, additive: true)
        self.compositePSO = makePSO(fragment: "hdrCompositeFS", format: RenderContext.pixelFormat, additive: false)

        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        bd.usage = [.shaderRead]
        bd.storageMode = .shared
        if let blk = device.makeTexture(descriptor: bd) {
            var zero: [UInt16] = [0, 0, 0, 0]
            blk.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 8)
            self.fallbackBlackTex = blk
        } else {
            self.fallbackBlackTex = nil
        }
    }

    /// Runs Jimenez 2014 bloom (when enabled and not bypassed) followed by exposure + tone mapping
    /// + IEC 61966-2-1 linear-to-sRGB OETF into `output` (`bgra8Unorm`).
    public func encode(
        hdrSource: MTLTexture,
        into output: MTLTexture,
        settings: HDRPostProcessSettings,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let compositePSO else { return }

        var activeBloomTex: MTLTexture?
        var activeMipCount = 0

        let wantsBloom = !settings.bypass && settings.bloomEnabled && settings.bloomIntensity > 0.0001
        if wantsBloom {
            ensureMipChain(width: hdrSource.width, height: hdrSource.height)
            if !bloomMips.isEmpty,
               let prefilterPSO = downsamplePrefilterPSO,
               let downPSO = downsamplePSO,
               let upPSO = upsamplePSO {
                activeMipCount = bloomMips.count
                let threshold = max(settings.bloomThreshold, 0.0)
                let knee = max(threshold * 0.5, 1.0e-4)
                let radius = max(settings.bloomRadius, 0.1)

                // 1. Progressive 13-tap Jimenez downsample chain (Karis average + soft knee on mip 0)
                var prevTex = hdrSource
                for (i, dstMip) in bloomMips.enumerated() {
                    let pass = MTLRenderPassDescriptor()
                    pass.colorAttachments[0].texture = dstMip
                    pass.colorAttachments[0].loadAction = .dontCare
                    pass.colorAttachments[0].storeAction = .store
                    guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
                    var u = BloomPassUniforms(
                        texelSize: SIMD2(1.0 / Float(max(1, prevTex.width)), 1.0 / Float(max(1, prevTex.height))),
                        threshold: threshold,
                        knee: knee,
                        radius: radius
                    )
                    enc.setRenderPipelineState(i == 0 ? prefilterPSO : downPSO)
                    enc.setFragmentTexture(prevTex, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<BloomPassUniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                    prevTex = dstMip
                }

                // 2. Progressive 9-tap tent-filter upsample additively back down to mip 0
                for i in stride(from: bloomMips.count - 1, through: 1, by: -1) {
                    let srcMip = bloomMips[i]
                    let dstMip = bloomMips[i - 1]
                    let pass = MTLRenderPassDescriptor()
                    pass.colorAttachments[0].texture = dstMip
                    pass.colorAttachments[0].loadAction = .load
                    pass.colorAttachments[0].storeAction = .store
                    guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
                    var u = BloomPassUniforms(
                        texelSize: SIMD2(1.0 / Float(max(1, srcMip.width)), 1.0 / Float(max(1, srcMip.height))),
                        threshold: threshold,
                        knee: knee,
                        radius: radius
                    )
                    enc.setRenderPipelineState(upPSO)
                    enc.setFragmentTexture(srcMip, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<BloomPassUniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }

                activeBloomTex = bloomMips[0]
            }
        }

        // 3. Composite HDR + Bloom -> Exposure -> Tone Mapping (ACES / AgX / None) -> sRGB 8-bit
        let compPass = MTLRenderPassDescriptor()
        compPass.colorAttachments[0].texture = output
        compPass.colorAttachments[0].loadAction = .dontCare
        compPass.colorAttachments[0].storeAction = .store
        guard let compEnc = commandBuffer.makeRenderCommandEncoder(descriptor: compPass) else { return }

        let gain = (activeBloomTex != nil && activeMipCount > 0)
            ? max(settings.bloomIntensity, 0.0) / Float(activeMipCount)
            : 0.0
        var cu = CompositeUniforms(
            mode: settings.bypass ? 3 : settings.tonemapMode.shaderMode,
            exposure: max(settings.exposure, 0.0),
            bloomGain: gain
        )
        compEnc.setRenderPipelineState(compositePSO)
        compEnc.setFragmentTexture(hdrSource, index: 0)
        compEnc.setFragmentTexture(activeBloomTex ?? fallbackBlackTex, index: 1)
        compEnc.setFragmentBytes(&cu, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
        compEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        compEnc.endEncoding()
    }

    private func ensureMipChain(width: Int, height: Int) {
        guard cachedSourceWidth != width || cachedSourceHeight != height || bloomMips.isEmpty else { return }
        cachedSourceWidth = width
        cachedSourceHeight = height
        bloomMips.removeAll(keepingCapacity: true)

        var mw = max(1, width / 2)
        var mh = max(1, height / 2)
        for level in 0..<6 {
            if mw < 2 || mh < 2 { break }
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: mw,
                height: mh,
                mipmapped: false
            )
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            if let tex = device.makeTexture(descriptor: d) {
                tex.label = "Krama HDR Bloom Mip \(level)"
                bloomMips.append(tex)
            }
            mw /= 2
            mh /= 2
        }
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HDRVertex {
        float4 pos [[position]];
        float2 uv;
    };

    struct BloomPassUniforms {
        float2 texelSize;
        float threshold;
        float knee;
        float radius;
        float pad0;
    };

    struct CompositeUniforms {
        uint mode;       // 0 = ACES, 1 = AgX, 2 = None, 3 = Bypass
        float exposure;
        float bloomGain;
        float pad0;
    };

    vertex HDRVertex hdrVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        HDRVertex o;
        o.pos = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);
        o.uv = float2(p.x, 1.0f - p.y);
        return o;
    }

    static inline float3 safeHDR(float3 c) {
        float3 clean = select(float3(0.0f), c, isfinite(c));
        return max(clean, 0.0f);
    }

    static inline float3 softThreshold(float3 color, float threshold, float knee) {
        float br = max(color.r, max(color.g, color.b));
        float soft = br - threshold + knee;
        soft = clamp(soft, 0.0f, 2.0f * knee);
        soft = (soft * soft) / (4.0f * knee + 1.0e-5f);
        float contribution = max(soft, br - threshold);
        contribution /= max(br, 1.0e-5f);
        return color * max(contribution, 0.0f);
    }

    static inline float karisWeight(float3 c) {
        float luma = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        return 1.0f / (1.0f + max(luma, 0.0f));
    }

    // Jimenez 2014 (Call of Duty: Advanced Warfare, SIGGRAPH) 13-tap downsample with optional Karis average.
    static float3 downsample13Tap(
        texture2d<float> src,
        float2 uv,
        float2 d,
        bool applyPrefilter,
        float threshold,
        float knee
    ) {
        constexpr sampler cs(address::clamp_to_edge, filter::linear);

        float3 A = safeHDR(src.sample(cs, uv + float2(-2.0f * d.x,  2.0f * d.y)).rgb);
        float3 B = safeHDR(src.sample(cs, uv + float2( 0.0f,        2.0f * d.y)).rgb);
        float3 C = safeHDR(src.sample(cs, uv + float2( 2.0f * d.x,  2.0f * d.y)).rgb);

        float3 J = safeHDR(src.sample(cs, uv + float2(-d.x,  d.y)).rgb);
        float3 K = safeHDR(src.sample(cs, uv + float2( d.x,  d.y)).rgb);

        float3 D = safeHDR(src.sample(cs, uv + float2(-2.0f * d.x,  0.0f)).rgb);
        float3 E = safeHDR(src.sample(cs, uv).rgb);
        float3 F = safeHDR(src.sample(cs, uv + float2( 2.0f * d.x,  0.0f)).rgb);

        float3 L = safeHDR(src.sample(cs, uv + float2(-d.x, -d.y)).rgb);
        float3 M = safeHDR(src.sample(cs, uv + float2( d.x, -d.y)).rgb);

        float3 G = safeHDR(src.sample(cs, uv + float2(-2.0f * d.x, -2.0f * d.y)).rgb);
        float3 H = safeHDR(src.sample(cs, uv + float2( 0.0f,       -2.0f * d.y)).rgb);
        float3 I = safeHDR(src.sample(cs, uv + float2( 2.0f * d.x, -2.0f * d.y)).rgb);

        if (applyPrefilter) {
            A = softThreshold(A, threshold, knee);
            B = softThreshold(B, threshold, knee);
            C = softThreshold(C, threshold, knee);
            J = softThreshold(J, threshold, knee);
            K = softThreshold(K, threshold, knee);
            D = softThreshold(D, threshold, knee);
            E = softThreshold(E, threshold, knee);
            F = softThreshold(F, threshold, knee);
            L = softThreshold(L, threshold, knee);
            M = softThreshold(M, threshold, knee);
            G = softThreshold(G, threshold, knee);
            H = softThreshold(H, threshold, knee);
            I = softThreshold(I, threshold, knee);

            float3 g0 = (J + K + L + M) * 0.25f;
            float3 g1 = (A + B + D + E) * 0.25f;
            float3 g2 = (B + C + E + F) * 0.25f;
            float3 g3 = (D + E + G + H) * 0.25f;
            float3 g4 = (E + F + H + I) * 0.25f;

            float w0 = 0.5f   * karisWeight(g0);
            float w1 = 0.125f * karisWeight(g1);
            float w2 = 0.125f * karisWeight(g2);
            float w3 = 0.125f * karisWeight(g3);
            float w4 = 0.125f * karisWeight(g4);
            return (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / max(w0 + w1 + w2 + w3 + w4, 1.0e-5f);
        }

        float3 res = E * 0.125f;
        res += (A + C + G + I) * 0.03125f;
        res += (B + D + F + H) * 0.0625f;
        res += (J + K + L + M) * 0.125f;
        return res;
    }

    fragment float4 bloomDownsamplePrefilterFS(
        HDRVertex in [[stage_in]],
        texture2d<float> src [[texture(0)]],
        constant BloomPassUniforms& u [[buffer(0)]]
    ) {
        return float4(downsample13Tap(src, in.uv, u.texelSize, true, u.threshold, u.knee), 1.0f);
    }

    fragment float4 bloomDownsampleFS(
        HDRVertex in [[stage_in]],
        texture2d<float> src [[texture(0)]],
        constant BloomPassUniforms& u [[buffer(0)]]
    ) {
        return float4(downsample13Tap(src, in.uv, u.texelSize, false, 0.0f, 1.0f), 1.0f);
    }

    // 9-tap 3x3 tent filter upsample (additively blended into mip i - 1).
    fragment float4 bloomUpsampleFS(
        HDRVertex in [[stage_in]],
        texture2d<float> src [[texture(0)]],
        constant BloomPassUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler cs(address::clamp_to_edge, filter::linear);
        float2 r = u.texelSize * u.radius;

        float3 tl = safeHDR(src.sample(cs, in.uv + float2(-r.x,  r.y)).rgb);
        float3 t  = safeHDR(src.sample(cs, in.uv + float2( 0.0f,  r.y)).rgb);
        float3 tr = safeHDR(src.sample(cs, in.uv + float2( r.x,  r.y)).rgb);

        float3 l  = safeHDR(src.sample(cs, in.uv + float2(-r.x, 0.0f)).rgb);
        float3 c  = safeHDR(src.sample(cs, in.uv).rgb);
        float3 ri = safeHDR(src.sample(cs, in.uv + float2( r.x, 0.0f)).rgb);

        float3 bl = safeHDR(src.sample(cs, in.uv + float2(-r.x, -r.y)).rgb);
        float3 b  = safeHDR(src.sample(cs, in.uv + float2( 0.0f, -r.y)).rgb);
        float3 br = safeHDR(src.sample(cs, in.uv + float2( r.x, -r.y)).rgb);

        float3 upsample = c * 4.0f + (t + b + l + ri) * 2.0f + (tl + tr + bl + br);
        return float4(upsample * (1.0f / 16.0f), 0.0f);
    }

    static constant float3x3 kACESInputMat = float3x3(
        float3(0.59719f, 0.07600f, 0.02840f),
        float3(0.35458f, 0.90834f, 0.13383f),
        float3(0.04823f, 0.01566f, 0.83777f)
    );
    static constant float3x3 kACESOutputMat = float3x3(
        float3( 1.60475f, -0.10208f, -0.00327f),
        float3(-0.53108f,  1.10813f, -0.07276f),
        float3(-0.07367f, -0.00605f,  1.07602f)
    );

    static constant float3x3 kLinearSRGBToRec2020 = float3x3(
        float3(0.6274f, 0.0691f, 0.0164f),
        float3(0.3293f, 0.9195f, 0.0880f),
        float3(0.0433f, 0.0113f, 0.8956f)
    );
    static constant float3x3 kLinearRec2020ToSRGB = float3x3(
        float3( 1.6605f, -0.1246f, -0.0182f),
        float3(-0.5876f,  1.1329f, -0.1006f),
        float3(-0.0728f, -0.0083f,  1.1187f)
    );
    static constant float3x3 kAgXInsetMatrix = float3x3(
        float3(0.856627153315983f, 0.137318972929847f, 0.11189821299995f),
        float3(0.0951212405381588f, 0.761241990602591f, 0.0767994186031903f),
        float3(0.0482516061458583f, 0.101439036467562f, 0.811302368396859f)
    );
    static constant float3x3 kAgXOutsetMatrix = float3x3(
        float3( 1.1271005818144368f, -0.1413297634984383f, -0.14132976349843826f),
        float3(-0.11060664309660323f, 1.157823702216272f, -0.11060664309660294f),
        float3(-0.016493938717834573f, -0.016493938717834257f, 1.2519364065950405f)
    );

    // ACES RRT+ODT Fitted (Stephen Hill), matching Satin/Pipelines/Library/Tonemapping/Aces.metal
    static float3 tonemapACES(float3 x) {
        float3 v = kACESInputMat * max(x, 0.0f) * 1.45f;
        float3 a = v * (v + 0.0245786f);
        float3 b = v * (1.035f * v + 0.4329510f) + 0.238081f;
        float3 r = max(kACESOutputMat * (a / b), 0.0f);
        float3 over = max(r - 0.90f, 0.0f);
        r = min(r, 0.90f) + (over * 0.098f) / (over + 0.098f);
        return clamp(r, 0.0f, 1.0f);
    }

    // Three.js MIT AgXToneMapping + Benjamin Wrensch Minimal AgX polynomial
    static float3 agxDefaultContrastApprox(float3 x) {
        float3 x2 = x * x;
        float3 x4 = x2 * x2;
        return + 15.5f     * x4 * x2
               - 40.14f    * x4 * x
               + 31.96f    * x4
               - 6.868f    * x2 * x
               + 0.4298f   * x2
               + 0.1191f   * x
               - 0.00232f;
    }

    static float3 tonemapAgX(float3 color) {
        const float AgxMinEv = -12.47393f;
        const float AgxMaxEv = 4.026069f;

        color = kLinearSRGBToRec2020 * max(color, 0.0f);
        color = kAgXInsetMatrix * color;
        color = max(color, 1.0e-10f);
        color = log2(color);
        color = (color - AgxMinEv) / (AgxMaxEv - AgxMinEv);
        color = clamp(color, 0.0f, 1.0f);
        color = agxDefaultContrastApprox(color);
        color = kAgXOutsetMatrix * color;
        color = pow(max(color, 0.0f), float3(2.2f));
        color = kLinearRec2020ToSRGB * color;
        return clamp(color, 0.0f, 1.0f);
    }

    // Exact IEC 61966-2-1 linear -> sRGB OETF
    static float3 linearToSRGB(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        float3 low = c * 12.92f;
        float3 high = 1.055f * pow(max(c, 0.0f), float3(1.0f / 2.4f)) - 0.055f;
        return select(high, low, c <= 0.0031308f);
    }

    fragment float4 hdrCompositeFS(
        HDRVertex in [[stage_in]],
        texture2d<float> sceneHDR [[texture(0)]],
        texture2d<float> bloomTex [[texture(1)]],
        constant CompositeUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler cs(address::clamp_to_edge, filter::linear);
        float4 src = sceneHDR.sample(cs, in.uv);
        if (u.mode == 3u) {
            return src;
        }

        float3 hdr = safeHDR(src.rgb);
        if (u.bloomGain > 0.0f) {
            hdr += safeHDR(bloomTex.sample(cs, in.uv).rgb) * u.bloomGain;
        }
        hdr *= max(u.exposure, 0.0f);

        float3 ldr;
        if (u.mode == 0u) {
            ldr = tonemapACES(hdr);
        } else if (u.mode == 1u) {
            ldr = tonemapAgX(hdr);
        } else {
            ldr = clamp(hdr, 0.0f, 1.0f);
        }

        return float4(linearToSRGB(ldr), clamp(src.a, 0.0f, 1.0f));
    }
    """
}
