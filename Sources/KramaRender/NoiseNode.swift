import Foundation
import KramaCore
import Metal

/// Unified 1D / 2D procedural noise generator (Perlin, Simplex, Cellular Worley) outputting both
/// a live GPU `MTLTexture` (`out`) and a 0...1 `Signal` scalar (`signal`) driven smoothly by
/// continuous `phase`. Designed so 3D volume/mesh noise slots cleanly in during Phase 9.
@MainActor
public final class NoiseNode: CanvasNode, DefaultValueProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var signalValue: Double = 0.5

    public enum Dimension: String, CaseIterable, Sendable {
        case d1 = "1D"
        case d2 = "2D"
    }

    public enum Algorithm: String, CaseIterable, Sendable {
        case perlin
        case simplex
        case cellular
    }

    public static let defaultParams: [String: ParamValue] = [
        "dimension": .string("2D"),
        "algorithm": .string("simplex"),
        "period": .float(1.0),
        "harmonics": .float(3),
        "roughness": .float(0.5),
        "spread": .float(2.0),
        "phase": .float(0.0),
        "amplitude": .float(1.0),
        "exponent": .float(1.0),
    ]

    private let context: RenderContext
    private var dimension: Dimension = .d2
    private var algorithm: Algorithm = .simplex
    private var period: Double = 1.0
    private var harmonics: Int = 3
    private var roughness: Double = 0.5
    private var spread: Double = 2.0
    private var phase: Double = 0.0
    private var wiredPhase: Double?
    private var amplitude: Double = 1.0
    private var exponent: Double = 1.0

    private let width = 512
    private let height = 512

    private struct NoiseUniforms {
        var period: Float
        var roughness: Float
        var spread: Float
        var phase: Float
        var amplitude: Float
        var exponent: Float
        var harmonics: Int32
        var algorithm: Int32
        var dimension: Int32
        var pad: SIMD3<Float> = .zero
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        let src = """
        #include <metal_stdlib>
        using namespace metal;

        struct NoiseUniforms {
            float period;
            float roughness;
            float spread;
            float phase;
            float amplitude;
            float exponent;
            int harmonics;
            int algorithm;
            int dimension;
            float3 pad;
        };

        struct NoiseV {
            float4 position [[position]];
            float2 uv;
        };

        vertex NoiseV noiseVS(uint vid [[vertex_id]]) {
            float2 q = float2(vid & 1, vid >> 1);
            NoiseV o;
            o.position = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
            o.uv = q;
            return o;
        }

        float3 mod289(float3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
        float4 mod289(float4 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
        float4 permute(float4 x) { return mod289(((x * 34.0) + 1.0) * x); }
        float4 taylorInvSqrt(float4 r) { return 1.79284291400159 - 0.85373472095314 * r; }

        float hash1(float p) {
            p = fract(p * 0.1031);
            p *= p + 33.33;
            p *= p + p;
            return fract(p);
        }

        float3 hash3(float3 p) {
            p = float3(
                dot(p, float3(127.1, 311.7, 74.7)),
                dot(p, float3(269.5, 183.3, 246.1)),
                dot(p, float3(113.5, 271.9, 124.6))
            );
            return fract(sin(p) * 43758.5453123);
        }

        float grad1(float ix, float dx) {
            float h = hash1(ix);
            float g = (h < 0.5) ? -1.0 : 1.0;
            return g * dx * 2.0;
        }

        float perlin1D(float x) {
            float i = floor(x);
            float f = x - i;
            float u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
            float n0 = grad1(i, f);
            float n1 = grad1(i + 1.0, f - 1.0);
            return clamp(0.5 + 0.5 * mix(n0, n1, u), 0.0, 1.0);
        }

        float simplex1D(float x) {
            float i0 = floor(x);
            float i1 = i0 + 1.0;
            float x0 = x - i0;
            float x1 = x0 - 1.0;
            float t0 = 1.0 - x0 * x0;
            t0 *= t0;
            float n0 = t0 * t0 * grad1(i0, x0);
            float t1 = 1.0 - x1 * x1;
            t1 *= t1;
            float n1 = t1 * t1 * grad1(i1, x1);
            return clamp(0.5 + 0.395 * (n0 + n1), 0.0, 1.0);
        }

        float cellular1D(float x) {
            float i = floor(x);
            float minDist = 1.0;
            for (int dx = -1; dx <= 1; dx++) {
                float cell = i + float(dx);
                float pt = cell + (0.15 + 0.7 * hash1(cell));
                minDist = min(minDist, abs(x - pt));
            }
            return clamp(minDist, 0.0, 1.0);
        }

        float perlinGrad3D(float3 cell, float3 d) {
            float3 r = normalize(hash3(cell) * 2.0 - 1.0);
            return dot(r, d);
        }

        float perlin3D(float3 p) {
            float3 pi = floor(p);
            float3 pf = p - pi;
            float3 w = pf * pf * pf * (pf * (pf * 6.0 - 15.0) + 10.0);

            float n000 = perlinGrad3D(pi + float3(0,0,0), pf - float3(0,0,0));
            float n100 = perlinGrad3D(pi + float3(1,0,0), pf - float3(1,0,0));
            float n010 = perlinGrad3D(pi + float3(0,1,0), pf - float3(0,1,0));
            float n110 = perlinGrad3D(pi + float3(1,1,0), pf - float3(1,1,0));
            float n001 = perlinGrad3D(pi + float3(0,0,1), pf - float3(0,0,1));
            float n101 = perlinGrad3D(pi + float3(1,0,1), pf - float3(1,0,1));
            float n011 = perlinGrad3D(pi + float3(0,1,1), pf - float3(0,1,1));
            float n111 = perlinGrad3D(pi + float3(1,1,1), pf - float3(1,1,1));

            float nx00 = mix(n000, n100, w.x);
            float nx10 = mix(n010, n110, w.x);
            float nx01 = mix(n001, n101, w.x);
            float nx11 = mix(n011, n111, w.x);
            float nxy0 = mix(nx00, nx10, w.y);
            float nxy1 = mix(nx01, nx11, w.y);
            return clamp(0.5 + 0.55 * mix(nxy0, nxy1, w.z), 0.0, 1.0);
        }

        float simplex3D(float3 v) {
            const float2 C = float2(1.0 / 6.0, 1.0 / 3.0);
            const float4 D = float4(0.0, 0.5, 1.0, 2.0);
            float3 i  = floor(v + dot(v, C.yyy));
            float3 x0 = v - i + dot(i, C.xxx);
            float3 g = step(x0.yzx, x0.xyz);
            float3 l = 1.0 - g;
            float3 i1 = min(g.xyz, l.zxy);
            float3 i2 = max(g.xyz, l.zxy);
            float3 x1 = x0 - i1 + C.xxx;
            float3 x2 = x0 - i2 + C.yyy;
            float3 x3 = x0 - D.yyy;
            i = mod289(i);
            float4 p = permute(permute(permute(
                      i.z + float4(0.0, i1.z, i2.z, 1.0))
                    + i.y + float4(0.0, i1.y, i2.y, 1.0))
                    + i.x + float4(0.0, i1.x, i2.x, 1.0));
            float n_ = 0.142857142857;
            float3 ns = n_ * D.wyz - D.xzx;
            float4 j = p - 49.0 * floor(p * ns.z * ns.z);
            float4 x_ = floor(j * ns.z);
            float4 y_ = floor(j - 7.0 * x_);
            float4 x = x_ * ns.x + ns.yyyy;
            float4 y = y_ * ns.x + ns.yyyy;
            float4 h = 1.0 - abs(x) - abs(y);
            float4 b0 = float4(x.xy, y.xy);
            float4 b1 = float4(x.zw, y.zw);
            float4 s0 = floor(b0) * 2.0 + 1.0;
            float4 s1 = floor(b1) * 2.0 + 1.0;
            float4 sh = -step(h, float4(0.0));
            float4 a0 = b0.xzyw + s0.xzyw * sh.xxyy;
            float4 a1 = b1.xzyw + s1.xzyw * sh.zzww;
            float3 p0 = float3(a0.xy, h.x);
            float3 p1 = float3(a0.zw, h.y);
            float3 p2 = float3(a1.xy, h.z);
            float3 p3 = float3(a1.zw, h.w);
            float4 norm = taylorInvSqrt(float4(dot(p0,p0), dot(p1,p1), dot(p2,p2), dot(p3,p3)));
            p0 *= norm.x; p1 *= norm.y; p2 *= norm.z; p3 *= norm.w;
            float4 m = max(0.6 - float4(dot(x0,x0), dot(x1,x1), dot(x2,x2), dot(x3,x3)), 0.0);
            m = m * m;
            float val = 42.0 * dot(m * m, float4(dot(p0,x0), dot(p1,x1), dot(p2,x2), dot(p3,x3)));
            return clamp(0.5 + 0.5 * val, 0.0, 1.0);
        }

        float cellular3D(float3 p) {
            float3 i = floor(p);
            float3 f = fract(p);
            float minDist = 1.732;
            for (int z = -1; z <= 1; z++) {
                for (int y = -1; y <= 1; y++) {
                    for (int x = -1; x <= 1; x++) {
                        float3 neighbor = float3(x, y, z);
                        float3 pt = neighbor + hash3(i + neighbor) - f;
                        minDist = min(minDist, length(pt));
                    }
                }
            }
            return clamp(minDist, 0.0, 1.0);
        }

        float sampleNoise1D(float x, int algo) {
            if (algo == 0) return perlin1D(x);
            if (algo == 2) return cellular1D(x);
            return simplex1D(x);
        }

        float sampleNoise2D(float3 p, int algo) {
            if (algo == 0) return perlin3D(p);
            if (algo == 2) return cellular3D(p);
            return simplex3D(p);
        }

        float evaluateFBM(float2 uv, constant NoiseUniforms& u) {
            float scale = 1.0 / max(u.period, 0.001);
            float freq = 1.0;
            float gain = 1.0;
            float sum = 0.0;
            float norm = 0.0;
            int octs = clamp(u.harmonics, 1, 8);
            for (int i = 0; i < octs; i++) {
                float n = 0.0;
                if (u.dimension == 0) {
                    n = sampleNoise1D((uv.x * scale + u.phase) * freq, u.algorithm);
                } else {
                    float3 p = float3(uv * scale * freq, u.phase * freq);
                    n = sampleNoise2D(p, u.algorithm);
                }
                sum += n * gain;
                norm += gain;
                freq *= u.spread;
                gain *= u.roughness;
            }
            float base = clamp(sum / max(norm, 1e-5), 0.0, 1.0);
            float shaped = pow(max(base, 0.0001), u.exponent);
            return clamp(shaped * u.amplitude, 0.0, 1.0);
        }

        fragment float4 noiseFS(NoiseV in [[stage_in]], constant NoiseUniforms& u [[buffer(0)]]) {
            float v = evaluateFBM(in.uv, u);
            if (u.dimension == 0) {
                float yCurve = 1.0 - v;
                float dist = abs(in.uv.y - yCurve);
                float line = 1.0 - smoothstep(0.005, 0.018, dist);
                float shade = mix(v * 0.35, 1.0, line);
                return float4(float3(shade), 1.0);
            }
            return float4(float3(v), 1.0);
        }
        """
        guard let lib = try? context.device.makeLibrary(source: src, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "noiseVS")
        d.fragmentFunction = lib.makeFunction(name: "noiseFS")
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("dimension", .choice(Dimension.allCases.map(\.rawValue)),
                      "1D waveform/signal or 2D procedural texture (3D arrives with Spatial)", group: "Noise"),
            ParamSpec("algorithm", .choice(Algorithm.allCases.map(\.rawValue)),
                      "noise algorithm: Perlin, Simplex, or Cellular", group: "Noise"),
            ParamSpec("period", .number(0.001...10.0), "wavelength / spatial period (0.001 to 10.0)", group: "Noise"),
            ParamSpec("harmonics", .number(1...8), "fBM octaves / harmonics (1 to 8 integers)", group: "Noise", step: 1),
            ParamSpec("roughness", .number(0.0...1.0), "octave amplitude falloff (0.0 to 1.0)", group: "Noise"),
            ParamSpec("spread", .number(1.0...4.0), "lacunarity / frequency multiplier per octave (1.0 to 4.0)", group: "Noise"),
            ParamSpec("phase", .number(-100...100), "endless phase offset (-∞ to +∞ floats)", group: "Noise", unbounded: true),
            ParamSpec("amplitude", .number(0.0...2.0), "output multiplier (0.0 to 2.0)", group: "Noise"),
            ParamSpec("exponent", .number(0.1...10.0), "power curve shaping (0.1 to 10.0)", group: "Noise"),
        ]
    }

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: width, height: height)
        self.signalValue = evaluateSignal()
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func setWiredPhase(_ value: Double?) {
        let changed = wiredPhase != value
        wiredPhase = value
        if changed {
            signalValue = evaluateSignal()
            needsRender = true
        }
    }

    private var effectivePhase: Double {
        phase + (wiredPhase ?? 0)
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("dimension", .string(let s)):
            if let d = Dimension(rawValue: s) { dimension = d }
        case ("algorithm", .string(let s)):
            if let a = Algorithm(rawValue: s.lowercased()) { algorithm = a }
        case ("period", .float(let v)):
            period = min(max(v, 0.001), 10.0)
        case ("harmonics", .float(let v)):
            harmonics = Int(clampingRounded: v, to: 1...8)
        case ("roughness", .float(let v)):
            roughness = min(max(v, 0.0), 1.0)
        case ("spread", .float(let v)):
            spread = min(max(v, 1.0), 4.0)
        case ("phase", .float(let v)):
            if v.isFinite { phase = v }
        case ("amplitude", .float(let v)):
            amplitude = min(max(v, 0.0), 2.0)
        case ("exponent", .float(let v)):
            exponent = min(max(v, 0.1), 10.0)
        default:
            return
        }
        signalValue = evaluateSignal()
        needsRender = true
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "dimension": .string(dimension.rawValue)
        case "algorithm": .string(algorithm.rawValue)
        case "period": .float(period)
        case "harmonics": .float(Double(harmonics))
        case "roughness": .float(roughness)
        case "spread": .float(spread)
        case "phase": .float(phase)
        case "amplitude": .float(amplitude)
        case "exponent": .float(exponent)
        default: nil
        }
    }

    // MARK: 1D CPU Signal Evaluation (matches GPU 1D Perlin / Simplex / Cellular fBM)

    @discardableResult
    public func evaluateSignal() -> Double {
        let scale = 1.0 / max(period, 0.001)
        let baseX = effectivePhase * scale
        var freq = 1.0
        var gain = 1.0
        var sum = 0.0
        var norm = 0.0
        for _ in 0..<harmonics {
            let x = baseX * freq
            let sample: Double
            switch algorithm {
            case .perlin: sample = Self.perlin1D(x)
            case .simplex: sample = Self.simplex1D(x)
            case .cellular: sample = Self.cellular1D(x)
            }
            sum += sample * gain
            norm += gain
            freq *= spread
            gain *= roughness
        }
        let base = min(max(sum / max(norm, 1e-5), 0), 1)
        let shaped = pow(max(base, 0.0001), exponent)
        return min(max(shaped * amplitude, 0), 1)
    }

    private static func fract(_ x: Double) -> Double { x - floor(x) }

    private static func hash1(_ x: Double) -> Double {
        var p = fract(x * 0.1031)
        p *= p + 33.33
        p *= p + p
        return fract(p)
    }

    private static func grad1(_ ix: Double, _ dx: Double) -> Double {
        (hash1(ix) < 0.5 ? -1.0 : 1.0) * dx * 2.0
    }

    private static func perlin1D(_ x: Double) -> Double {
        let i = floor(x)
        let f = x - i
        let u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0)
        let n0 = grad1(i, f)
        let n1 = grad1(i + 1.0, f - 1.0)
        return min(max(0.5 + 0.5 * (n0 + (n1 - n0) * u), 0), 1)
    }

    private static func simplex1D(_ x: Double) -> Double {
        let i0 = floor(x)
        let i1 = i0 + 1.0
        let x0 = x - i0
        let x1 = x0 - 1.0
        var t0 = 1.0 - x0 * x0
        t0 *= t0
        let n0 = t0 * t0 * grad1(i0, x0)
        var t1 = 1.0 - x1 * x1
        t1 *= t1
        let n1 = t1 * t1 * grad1(i1, x1)
        return min(max(0.5 + 0.395 * (n0 + n1), 0), 1)
    }

    private static func cellular1D(_ x: Double) -> Double {
        let i = floor(x)
        var minDist = 1.0
        for dx in -1...1 {
            let cell = i + Double(dx)
            let pt = cell + (0.15 + 0.7 * hash1(cell))
            minDist = min(minDist, abs(x - pt))
        }
        return min(max(minDist, 0), 1)
    }

    // MARK: GPU Render

    public func render(_ commandBuffer: MTLCommandBuffer) {
        needsRender = false
        if outputTexture == nil {
            outputTexture = try? context.makeTarget(width: width, height: height)
        }
        guard let dst = outputTexture, let pso = pipeline else { return }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        let algoIndex: Int32 = switch algorithm {
        case .perlin: 0
        case .simplex: 1
        case .cellular: 2
        }
        var u = NoiseUniforms(
            period: Float(period),
            roughness: Float(roughness),
            spread: Float(spread),
            phase: Float(effectivePhase),
            amplitude: Float(amplitude),
            exponent: Float(exponent),
            harmonics: Int32(harmonics),
            algorithm: algoIndex,
            dimension: dimension == .d1 ? 0 : 1
        )
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&u, length: MemoryLayout<NoiseUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }
}
