import Foundation
import KramaCore
import Metal

/// Unified procedural gradient generator (`horizontal`, `vertical`, `radial`, `circular`)
/// and Texture LUT remapper (`in` optional texture -> color ramp) with live RGBA GPU
/// output (`out`) and normalized scalar signal output (`signal`).
@MainActor
public final class RampNode: CanvasNode, TextureInputNode, DefaultValueProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }
    public private(set) var signalValue: Double = 0.0

    public enum RampType: String, CaseIterable, Sendable {
        case horizontal
        case vertical
        case radial
        case circular
    }

    public enum SourceChannel: String, CaseIterable, Sendable {
        case luminance
        case red
        case green
        case blue
        case alpha
    }

    public enum Interpolation: String, CaseIterable, Sendable {
        case linear
        case smooth
        case cubic
        case step
    }

    public enum ColorSpace: String, CaseIterable, Sendable {
        case rgb
        case hsv
        case oklab
    }

    public enum ExtendMode: String, CaseIterable, Sendable {
        case clamp
        case `repeat`
        case mirror
    }

    public struct Stop: Equatable, Sendable {
        public var position: Double
        public var color: RGBColor

        public init(position: Double, color: RGBColor) {
            self.position = min(max(position, 0), 1)
            self.color = color
        }
    }

    public static let maxStops = 16
    public static let defaultStopsString = "0:#000000,1:#FFFFFF"

    public static let defaultParams: [String: ParamValue] = [
        "type": .string("horizontal"),
        "source_channel": .string("luminance"),
        "interpolation": .string("linear"),
        "color_space": .string("rgb"),
        "extend": .string("clamp"),
        "period": .float(1.0),
        "phase": .float(0.0),
        "angle": .float(0.0),
        "center_x": .float(0.5),
        "center_y": .float(0.5),
        "softness": .float(1.0),
        "stops": .string(defaultStopsString),
        "start_color": .string("#000000"),
        "end_color": .string("#FFFFFF"),
    ]

    private let context: RenderContext
    private var rampType: RampType = .horizontal
    private var sourceChannel: SourceChannel = .luminance
    private var interpolation: Interpolation = .linear
    private var colorSpace: ColorSpace = .rgb
    private var extendMode: ExtendMode = .clamp
    private var period: Double = 1.0
    private var phase: Double = 0.0
    private var wiredPhase: Double?
    private var angle: Double = 0.0
    private var centerX: Double = 0.5
    private var centerY: Double = 0.5
    private var softness: Double = 1.0
    private var stops: [Stop] = [
        Stop(position: 0, color: RGBColor(r: 0, g: 0, b: 0)),
        Stop(position: 1, color: RGBColor(r: 1, g: 1, b: 1)),
    ]
    private var inputTexture: MTLTexture?

    private let defaultWidth = 512
    private let defaultHeight = 512

    private struct RampUniforms {
        var period: Float
        var phase: Float
        var angleRad: Float
        var centerX: Float
        var centerY: Float
        var softness: Float
        var rampType: Int32
        var sourceChannel: Int32
        var interpolation: Int32
        var colorSpace: Int32
        var extendMode: Int32
        var hasInput: Int32
        var stopCount: Int32
        var pad0: Int32 = 0
        var pad1: SIMD2<Int32> = .zero
        // (r, g, b, position) for up to 16 sorted stops.
        var stops: (
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
        )
        // Per-stop alpha values packed into 4 float4 vectors (indices 0..15).
        var stopAlphas: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        let src = """
        #include <metal_stdlib>
        using namespace metal;

        struct RampUniforms {
            float period;
            float phase;
            float angleRad;
            float centerX;
            float centerY;
            float softness;
            int rampType;
            int sourceChannel;
            int interpolation;
            int colorSpace;
            int extendMode;
            int hasInput;
            int stopCount;
            int pad0;
            int2 pad1;
            float4 stops[16];
            float4 stopAlphas[4];
        };

        float stopAlpha(constant RampUniforms& u, int i) {
            return u.stopAlphas[i >> 2][i & 3];
        }

        struct RampV {
            float4 position [[position]];
            float2 uv;
        };

        vertex RampV rampVS(uint vid [[vertex_id]]) {
            float2 q = float2(vid & 1, vid >> 1);
            RampV o;
            o.position = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
            o.uv = q;
            return o;
        }

        float applyExtend(float t, int mode) {
            if (mode == 1) {
                return fract(t);
            } else if (mode == 2) {
                float m = fmod(abs(t), 2.0);
                return m <= 1.0 ? m : (2.0 - m);
            }
            return clamp(t, 0.0, 1.0);
        }

        float3 rgbToHsv(float3 c) {
            float4 K = float4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
            float4 p = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
            float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
            float d = q.x - min(q.w, q.y);
            float e = 1.0e-10;
            return float3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
        }

        float3 hsvToRgb(float3 c) {
            float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
            float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
            return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
        }

        float3 srgbToLinear(float3 c) {
            float3 low = c / 12.92;
            float3 high = pow(max((c + 0.055) / 1.055, float3(0.0)), float3(2.4));
            return select(high, low, c <= 0.04045);
        }

        float3 linearToSrgb(float3 c) {
            float3 clamped = max(c, float3(0.0));
            float3 low = clamped * 12.92;
            float3 high = 1.055 * pow(clamped, float3(1.0 / 2.4)) - 0.055;
            return clamp(select(high, low, clamped <= 0.0031308), 0.0, 1.0);
        }

        float3 rgbToOklab(float3 srgb) {
            float3 c = srgbToLinear(srgb);
            float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
            float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
            float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
            float l_ = pow(max(l, 0.0), 1.0 / 3.0);
            float m_ = pow(max(m, 0.0), 1.0 / 3.0);
            float s_ = pow(max(s, 0.0), 1.0 / 3.0);
            return float3(
                0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
                1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
                0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
            );
        }

        float3 oklabToRgb(float3 lab) {
            float l_ = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
            float m_ = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
            float s_ = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;
            float l = l_ * l_ * l_;
            float m = m_ * m_ * m_;
            float s = s_ * s_ * s_;
            float3 lin = float3(
                +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
            );
            return linearToSrgb(lin);
        }

        float3 blendColors(float3 a, float3 b, float f, int colorSpace) {
            if (colorSpace == 1) {
                float3 ha = rgbToHsv(a);
                float3 hb = rgbToHsv(b);
                if (ha.y < 1e-4) ha.x = hb.x;
                if (hb.y < 1e-4) hb.x = ha.x;
                float dh = hb.x - ha.x;
                if (dh > 0.5) ha.x += 1.0;
                else if (dh < -0.5) hb.x += 1.0;
                float3 h = mix(ha, hb, f);
                h.x = fract(h.x);
                return hsvToRgb(h);
            } else if (colorSpace == 2) {
                return oklabToRgb(mix(rgbToOklab(a), rgbToOklab(b), f));
            }
            return mix(a, b, f);
        }

        float3 catmullRom(float3 p0, float3 p1, float3 p2, float3 p3, float t) {
            float t2 = t * t;
            float t3 = t2 * t;
            return clamp(0.5 * ((2.0 * p1) +
                                (-p0 + p2) * t +
                                (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
                                (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3), 0.0, 1.0);
        }

        fragment float4 rampFS(RampV in [[stage_in]],
                               constant RampUniforms& u [[buffer(0)]],
                               texture2d<float> inTex [[texture(0)]]) {
            constexpr sampler s(address::clamp_to_edge, filter::linear);
            float per = max(u.period, 0.001);
            float rawT = 0.0;

            if (u.hasInput != 0) {
                float4 src = inTex.sample(s, in.uv);
                float v = 0.0;
                if (u.sourceChannel == 0) v = dot(src.rgb, float3(0.2126, 0.7152, 0.0722));
                else if (u.sourceChannel == 1) v = src.r;
                else if (u.sourceChannel == 2) v = src.g;
                else if (u.sourceChannel == 3) v = src.b;
                else v = src.a;
                rawT = v / per + u.phase;
            } else {
                float2 center = float2(u.centerX, u.centerY);
                float2 p = in.uv - center;
                float cs = cos(-u.angleRad);
                float sn = sin(-u.angleRad);
                float2 rot = float2(p.x * cs - p.y * sn, p.x * sn + p.y * cs);
                if (u.rampType == 0) {
                    rawT = rot.x / per + 0.5 + u.phase;
                } else if (u.rampType == 1) {
                    rawT = rot.y / per + 0.5 + u.phase;
                } else if (u.rampType == 2) {
                    rawT = (length(p) * 2.0) / per + u.phase;
                } else {
                    float a = atan2(rot.y, rot.x) / 6.28318530718 + 0.5;
                    rawT = a / per + u.phase;
                }
            }

            float t = applyExtend(rawT, u.extendMode);
            t = pow(max(t, 0.0), max(u.softness, 0.01));
            t = clamp(t, 0.0, 1.0);

            int count = clamp(u.stopCount, 2, 16);
            if (t <= u.stops[0].w) {
                float a0 = stopAlpha(u, 0);
                return float4(u.stops[0].rgb * a0, a0);
            }
            if (t >= u.stops[count - 1].w) {
                float aLast = stopAlpha(u, count - 1);
                return float4(u.stops[count - 1].rgb * aLast, aLast);
            }

            int idx = 0;
            for (int i = 0; i < count - 1; ++i) {
                if (t <= u.stops[i + 1].w) {
                    idx = i;
                    break;
                }
            }

            float4 s1 = u.stops[idx];
            float4 s2 = u.stops[idx + 1];
            float a1 = stopAlpha(u, idx);
            float a2 = stopAlpha(u, idx + 1);
            float span = max(s2.w - s1.w, 1e-5);
            float f = clamp((t - s1.w) / span, 0.0, 1.0);

            if (u.interpolation == 3) {
                return float4(s1.rgb * a1, a1);
            }
            if (u.interpolation == 1) {
                f = f * f * (3.0 - 2.0 * f);
            } else if (u.interpolation == 2 && u.colorSpace == 0) {
                float3 c0 = u.stops[max(idx - 1, 0)].rgb;
                float3 c3 = u.stops[min(idx + 2, count - 1)].rgb;
                float a0 = stopAlpha(u, max(idx - 1, 0));
                float a3 = stopAlpha(u, min(idx + 2, count - 1));
                float3 rgb = catmullRom(c0, s1.rgb, s2.rgb, c3, f);
                float a = catmullRom(float3(a0), float3(a1), float3(a2), float3(a3), f).x;
                return float4(rgb * a, a);
            } else if (u.interpolation == 2) {
                f = f * f * (3.0 - 2.0 * f);
            }

            float3 rgb = blendColors(s1.rgb, s2.rgb, f, u.colorSpace);
            float a = mix(a1, a2, f);
            return float4(rgb * a, a);
        }
        """
        guard let lib = try? context.device.makeLibrary(source: src, options: nil),
              let vs = lib.makeFunction(name: "rampVS"),
              let fs = lib.makeFunction(name: "rampFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var fallbackTexture: MTLTexture? = {
        try? context.makeTarget(width: 2, height: 2)
    }()

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("type", .choice(RampType.allCases.map(\.rawValue)),
                      "gradient geometry: horizontal, vertical, radial, or circular", group: "Ramp"),
            ParamSpec("source_channel", .choice(SourceChannel.allCases.map(\.rawValue)),
                      "channel sampled when 'in' texture LUT input is wired", group: "Ramp"),
            ParamSpec("interpolation", .choice(Interpolation.allCases.map(\.rawValue)),
                      "curve between color stops: linear, smooth, cubic, or hard step", group: "Ramp"),
            ParamSpec("color_space", .choice(ColorSpace.allCases.map(\.rawValue)),
                      "color blending space: RGB, HSV, or perceptual OKLab", group: "Ramp"),
            ParamSpec("extend", .choice(ExtendMode.allCases.map(\.rawValue)),
                      "out-of-range behavior: clamp, repeat, or mirror", group: "Ramp"),
            ParamSpec("period", .number(0.05...10.0), "gradient wavelength / tiling scale (0.05 to 10.0)", group: "Ramp"),
            ParamSpec("phase", .number(-100...100), "endless phase offset (-∞ to +∞ floats)", group: "Ramp", unbounded: true),
            ParamSpec("angle", .number(-180...180), "gradient angle in degrees (-180 to 180)", group: "Ramp"),
            ParamSpec("center_x", .number(0...1), "horizontal center pivot (0.0 to 1.0)", group: "Ramp"),
            ParamSpec("center_y", .number(0...1), "vertical center pivot (0.0 to 1.0)", group: "Ramp"),
            ParamSpec("softness", .number(0.1...5.0), "power bias / falloff curve (0.1 to 5.0)", group: "Ramp"),
            ParamSpec("stops", .text, "gradient stops (pos:#RRGGBB or pos:#RRGGBBAA, ...)", group: "Stops"),
            ParamSpec("start_color", .color, "first stop color (live RGBA / Hue MOD synced with gradient bar)", group: "Stops"),
            ParamSpec("end_color", .color, "last stop color (live RGBA / Hue MOD synced with gradient bar)", group: "Stops"),
        ]
    }

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: defaultWidth, height: defaultHeight)
        self.signalValue = evaluateSignal()
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"]
        if (inputTexture == nil) != (next == nil) || (inputTexture !== next && next == nil) {
            needsRender = true
        }
        inputTexture = next
    }

    public func markDirty() {
        needsRender = true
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
        case ("type", .string(let s)):
            if let next = RampType(rawValue: s.lowercased()) { rampType = next }
        case ("source_channel", .string(let s)):
            if let next = SourceChannel(rawValue: s.lowercased()) { sourceChannel = next }
        case ("interpolation", .string(let s)):
            if let next = Interpolation(rawValue: s.lowercased()) { interpolation = next }
        case ("color_space", .string(let s)):
            if let next = ColorSpace(rawValue: s.lowercased()) { colorSpace = next }
        case ("extend", .string(let s)):
            if let next = ExtendMode(rawValue: s.lowercased()) { extendMode = next }
        case ("period", .float(let v)):
            period = min(max(v, 0.05), 10.0)
        case ("phase", .float(let v)):
            if v.isFinite { phase = v }
        case ("angle", .float(let v)):
            angle = min(max(v, -180.0), 180.0)
        case ("center_x", .float(let v)):
            centerX = min(max(v, 0.0), 1.0)
        case ("center_y", .float(let v)):
            centerY = min(max(v, 0.0), 1.0)
        case ("softness", .float(let v)):
            softness = min(max(v, 0.1), 5.0)
        case ("stops", .string(let s)):
            let parsed = Self.parseStops(s)
            if !parsed.isEmpty { stops = parsed }
        case ("start_color", .string(let s)):
            guard let rgb = RGBColor(hex: s) else { return }
            if stops.isEmpty {
                stops = [Stop(position: 0, color: rgb), Stop(position: 1, color: RGBColor(r: 1, g: 1, b: 1))]
            } else {
                stops[0].color = rgb
            }
        case ("end_color", .string(let s)):
            guard let rgb = RGBColor(hex: s) else { return }
            if stops.count < 2 {
                stops = [Stop(position: 0, color: RGBColor(r: 0, g: 0, b: 0)), Stop(position: 1, color: rgb)]
            } else {
                stops[stops.count - 1].color = rgb
            }
        default:
            return
        }
        signalValue = evaluateSignal()
        needsRender = true
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "type": .string(rampType.rawValue)
        case "source_channel": .string(sourceChannel.rawValue)
        case "interpolation": .string(interpolation.rawValue)
        case "color_space": .string(colorSpace.rawValue)
        case "extend": .string(extendMode.rawValue)
        case "period": .float(period)
        case "phase": .float(phase)
        case "angle": .float(angle)
        case "center_x": .float(centerX)
        case "center_y": .float(centerY)
        case "softness": .float(softness)
        case "stops": .string(Self.formatStops(stops))
        case "start_color": .string((stops.first?.color ?? RGBColor(r: 0, g: 0, b: 0)).hex)
        case "end_color": .string((stops.last?.color ?? RGBColor(r: 1, g: 1, b: 1)).hex)
        default: nil
        }
    }

    // MARK: Stop Serialization & Sampling

    public static func parseStops(_ raw: String) -> [Stop] {
        var parsed: [Stop] = []
        for token in raw.split(separator: ",") {
            let parts = token.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2,
                  let rawPos = Double(parts[0]), rawPos.isFinite,
                  let rgb = RGBColor(hex: parts[1]) else { continue }
            parsed.append(Stop(position: rawPos.clampedFinite(to: 0...1), color: rgb))
            if parsed.count >= maxStops { break }
        }
        if parsed.count < 2 {
            return [
                Stop(position: 0, color: RGBColor(r: 0, g: 0, b: 0)),
                Stop(position: 1, color: RGBColor(r: 1, g: 1, b: 1)),
            ]
        }
        return parsed.enumerated().sorted { a, b in
            if a.element.position == b.element.position { return a.offset < b.offset }
            return a.element.position < b.element.position
        }.map(\.element)
    }

    public static func formatStops(_ stops: [Stop]) -> String {
        let sorted = stops.prefix(maxStops)
        return sorted.map { stop in
            let p = (stop.position.clampedFinite(to: 0...1) * 1000).rounded() / 1000
            let posText = p == p.rounded() ? String(Int(clampingRounded: p, to: 0...1)) : String(format: "%.3g", p)
            return "\(posText):\(stop.color.hex)"
        }.joined(separator: ",")
    }

    @discardableResult
    public func evaluateSignal() -> Double {
        let rawT = effectivePhase / max(period, 0.05)
        let extended: Double
        switch extendMode {
        case .clamp:
            extended = min(max(rawT, 0), 1)
        case .repeat:
            extended = rawT - floor(rawT)
        case .mirror:
            let m = abs(rawT).truncatingRemainder(dividingBy: 2.0)
            extended = m <= 1.0 ? m : (2.0 - m)
        }
        let shaped = pow(max(extended, 0), max(softness, 0.01))
        let c = sampleColor(at: shaped)
        return min(max(0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b, 0), 1)
    }

    public func sampleColor(at position: Double) -> RGBColor {
        let t = min(max(position, 0), 1)
        guard stops.count >= 2 else { return stops.first?.color ?? RGBColor(r: 0, g: 0, b: 0) }
        if t <= stops[0].position { return stops[0].color }
        if t >= stops[stops.count - 1].position { return stops[stops.count - 1].color }

        var idx = 0
        for i in 0..<(stops.count - 1) where t <= stops[i + 1].position {
            idx = i
            break
        }
        let s1 = stops[idx], s2 = stops[idx + 1]
        if interpolation == .step { return s1.color }
        let span = max(s2.position - s1.position, 1e-5)
        var f = min(max((t - s1.position) / span, 0), 1)
        if interpolation == .smooth || interpolation == .cubic {
            f = f * f * (3.0 - 2.0 * f)
        }
        return RGBColor(
            r: s1.color.r + (s2.color.r - s1.color.r) * f,
            g: s1.color.g + (s2.color.g - s1.color.g) * f,
            b: s1.color.b + (s2.color.b - s1.color.b) * f,
            a: s1.color.a + (s2.color.a - s1.color.a) * f
        )
    }

    // MARK: GPU Render

    public func render(_ commandBuffer: MTLCommandBuffer) {
        needsRender = false
        let targetW = max(1, inputTexture?.width ?? defaultWidth)
        let targetH = max(1, inputTexture?.height ?? defaultHeight)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH)
        }
        guard let dst = outputTexture, let pso = pipeline else { return }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }

        var packedStops: [SIMD4<Float>] = Array(repeating: .zero, count: Self.maxStops)
        var packedAlphas: [Float] = Array(repeating: 1.0, count: Self.maxStops)
        let count = min(max(stops.count, 2), Self.maxStops)
        for i in 0..<count {
            let s = stops[i]
            packedStops[i] = SIMD4<Float>(Float(s.color.r), Float(s.color.g), Float(s.color.b), Float(s.position))
            packedAlphas[i] = Float(s.color.a)
        }
        let alphaVecs: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (
            SIMD4<Float>(packedAlphas[0], packedAlphas[1], packedAlphas[2], packedAlphas[3]),
            SIMD4<Float>(packedAlphas[4], packedAlphas[5], packedAlphas[6], packedAlphas[7]),
            SIMD4<Float>(packedAlphas[8], packedAlphas[9], packedAlphas[10], packedAlphas[11]),
            SIMD4<Float>(packedAlphas[12], packedAlphas[13], packedAlphas[14], packedAlphas[15])
        )

        let typeIdx: Int32 = switch rampType {
        case .horizontal: 0
        case .vertical: 1
        case .radial: 2
        case .circular: 3
        }
        let chanIdx: Int32 = switch sourceChannel {
        case .luminance: 0
        case .red: 1
        case .green: 2
        case .blue: 3
        case .alpha: 4
        }
        let interpIdx: Int32 = switch interpolation {
        case .linear: 0
        case .smooth: 1
        case .cubic: 2
        case .step: 3
        }
        let csIdx: Int32 = switch colorSpace {
        case .rgb: 0
        case .hsv: 1
        case .oklab: 2
        }
        let extIdx: Int32 = switch extendMode {
        case .clamp: 0
        case .repeat: 1
        case .mirror: 2
        }

        var u = RampUniforms(
            period: Float(period),
            phase: Float(effectivePhase),
            angleRad: Float(angle * .pi / 180.0),
            centerX: Float(centerX),
            centerY: Float(centerY),
            softness: Float(softness),
            rampType: typeIdx,
            sourceChannel: chanIdx,
            interpolation: interpIdx,
            colorSpace: csIdx,
            extendMode: extIdx,
            hasInput: inputTexture != nil ? 1 : 0,
            stopCount: Int32(count),
            stops: (
                packedStops[0], packedStops[1], packedStops[2], packedStops[3],
                packedStops[4], packedStops[5], packedStops[6], packedStops[7],
                packedStops[8], packedStops[9], packedStops[10], packedStops[11],
                packedStops[12], packedStops[13], packedStops[14], packedStops[15]
            ),
            stopAlphas: alphaVecs
        )

        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&u, length: MemoryLayout<RampUniforms>.stride, index: 0)
        enc.setFragmentTexture(inputTexture ?? fallbackTexture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }
}
