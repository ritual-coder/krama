import Foundation
import KramaCore
import Metal

/// Multi-layer GPU texture mixer with blend modes, opacity, solo/bypass, and Preview/Program crossfading (`KRAMA_SPEC.md` Phase 6.2).
@MainActor
public final class MixNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public static let maxLayers = 8
    public static let resolutionPresets: [(label: String, width: Int, height: Int)] = [
        ("Auto", 1280, 720),
        ("1280×720 (16:9)", 1280, 720),
        ("1920×1080 (16:9)", 1920, 1080),
        ("1080×1080 (1:1 Square)", 1080, 1080),
        ("1080×1920 (9:16 Vertical)", 1080, 1920),
        ("1440×1080 (4:3)", 1440, 1080),
        ("1920×816 (2.35:1 Cinema)", 1920, 816),
        ("Custom", 1280, 720),
    ]

    public struct LayerConfig: Sendable, Equatable {
        public var blend: BlendMode = .normal
        public var opacity: Float = 1
        public var bypass = false
        public var solo = false

        public init(blend: BlendMode = .normal, opacity: Float = 1, bypass: Bool = false, solo: Bool = false) {
            self.blend = blend
            self.opacity = opacity
            self.bypass = bypass
            self.solo = solo
        }
    }

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private let blendPipeline: MTLRenderPipelineState
    private let clearPipeline: MTLRenderPipelineState
    private var inputs: [String: MTLTexture] = [:]
    private var ping: MTLTexture?
    private var pong: MTLTexture?
    private var resolutionPreset: String = "Auto"
    private var pixels = (width: 1280, height: 720)
    private var dirty = true

    public var layerCount = 4 {
        didSet {
            let clamped = min(max(layerCount, 1), Self.maxLayers)
            if layerCount != clamped { layerCount = clamped }
            dirty = true
        }
    }
    public var masterOpacity: Float = 1 { didSet { dirty = true } }
    public var crossfade: Float = 0 { didSet { dirty = true } }
    public var crossfaderCurve: String = "linear" { didSet { dirty = true } }
    public var layerConfigs: [LayerConfig] = Array(repeating: LayerConfig(), count: maxLayers) {
        didSet { dirty = true }
    }

    private struct MixUniforms {
        var mode: Int32
        var opacity: Float
        var pad0: Float = 0
        var pad1: Float = 0
    }

    public init(id: NodeID, context: RenderContext, layerCount: Int = 4, width: Int = 1280, height: Int = 720) throws {
        self.id = id
        self.context = context
        self.layerCount = min(max(layerCount, 1), Self.maxLayers)
        self.pixels = (max(1, width), max(1, height))
        let lib = try context.device.makeLibrary(source: Self.shaderSource, options: nil)
        blendPipeline = try Self.makePipeline(device: context.device, library: lib, fragment: "mixBlendFS")
        clearPipeline = try Self.makePipeline(device: context.device, library: lib, fragment: "mixClearFS")
    }

    private static func makePipeline(device: MTLDevice, library: MTLLibrary, fragment: String) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "mixVS")
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try device.makeRenderPipelineState(descriptor: d)
    }

    public func setPixelSize(width: Int, height: Int) {
        guard resolutionPreset == "Auto" else { return }
        let next = (max(1, width), max(1, height))
        guard next != pixels else { return }
        pixels = next
        dirty = true
    }

    public var needsRender: Bool { dirty }

    public var expectedInputPorts: [KramaCore.Port] {
        (1...layerCount).map { KramaCore.Port("layer\($0)", .texture) } + [KramaCore.Port("preview", .texture)]
    }

    public var paramSpecs: [ParamSpec] {
        var list = [
            ParamSpec("resolution", .choice(Self.resolutionPresets.map(\.label)), "Output mix resolution & aspect ratio (Auto follows canvas pane; presets lock exact output dimensions)", group: "Mix"),
        ]
        if resolutionPreset == "Custom" {
            list += [
                ParamSpec("width", .number(256...4096), "Custom mix output width in pixels", group: "Mix", step: 16),
                ParamSpec("height", .number(256...4096), "Custom mix output height in pixels", group: "Mix", step: 16),
            ]
        }
        list += [
            ParamSpec("layers", .number(1...Double(Self.maxLayers)), "number of active mix layers", group: "Mix", step: 1),
            ParamSpec("master_opacity", .number(0...1), "overall mix output opacity", group: "Mix"),
            ParamSpec("crossfade", .number(0...1), "0 shows Program layers, 1 shows Preview bus", group: "Mix"),
        ]
        for i in 1...layerCount {
            let g = "Layer \(i)"
            list += [
                ParamSpec("layer\(i)_blend", .choice(BlendMode.choiceLabels), "compositing blend mode", group: g),
                ParamSpec("layer\(i)_opacity", .number(0...1), "layer opacity", group: g),
                ParamSpec("layer\(i)_bypass", .bool, "mute this layer", group: g),
                ParamSpec("layer\(i)_solo", .bool, "isolate soloed layers", group: g),
            ]
        }
        return list
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("resolution", .string(let s)):
            if let match = Self.resolutionPresets.first(where: { $0.label.caseInsensitiveCompare(s) == .orderedSame }) {
                resolutionPreset = match.label
                if match.label != "Auto" && match.label != "Custom" {
                    pixels = (match.width, match.height)
                    dirty = true
                }
            }
        case ("width", .float(let v)):
            let w = min(max(Int(v.rounded()), 256), 4096)
            if w != pixels.width || resolutionPreset != "Custom" {
                resolutionPreset = "Custom"
                pixels = (w, pixels.height)
                dirty = true
            }
        case ("height", .float(let v)):
            let h = Int(clampingRounded: v, to: 256...4096)
            if h != pixels.height || resolutionPreset != "Custom" {
                resolutionPreset = "Custom"
                pixels = (pixels.width, h)
                dirty = true
            }
        case ("layers", .float(let v)):
            layerCount = Int(clampingRounded: v, to: 1...Self.maxLayers)
        case ("master_opacity", .float(let v)):
            masterOpacity = Float(min(max(v, 0), 1))
        case ("crossfade", .float(let v)):
            crossfade = Float(min(max(v, 0), 1))
        default:
            guard let (idx, field) = Self.parseLayerParam(name), idx < Self.maxLayers else { return }
            switch (field, value) {
            case ("blend", .string(let s)):
                if let mode = BlendMode.from(label: s) { layerConfigs[idx].blend = mode }
            case ("opacity", .float(let v)):
                layerConfigs[idx].opacity = Float(min(max(v, 0), 1))
            case ("bypass", .bool(let b)):
                layerConfigs[idx].bypass = b
            case ("solo", .bool(let s)):
                layerConfigs[idx].solo = s
            default: break
            }
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "resolution": return .string(resolutionPreset)
        case "width": return .float(Double(pixels.width))
        case "height": return .float(Double(pixels.height))
        case "layers": return .float(Double(layerCount))
        case "master_opacity": return .float(Double(masterOpacity))
        case "crossfade": return .float(Double(crossfade))
        default:
            guard let (idx, field) = Self.parseLayerParam(name), idx < Self.maxLayers else { return nil }
            switch field {
            case "blend": return .string(layerConfigs[idx].blend.label)
            case "opacity": return .float(Double(layerConfigs[idx].opacity))
            case "bypass": return .bool(layerConfigs[idx].bypass)
            case "solo": return .bool(layerConfigs[idx].solo)
            default: return nil
            }
        }
    }

    private static func parseLayerParam(_ name: String) -> (index: Int, field: String)? {
        guard name.hasPrefix("layer"), let underscore = name.firstIndex(of: "_") else { return nil }
        let numPart = name[name.index(name.startIndex, offsetBy: 5)..<underscore]
        guard let num = Int(numPart), num >= 1 else { return nil }
        let field = String(name[name.index(after: underscore)...])
        return (num - 1, field)
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures
        dirty = true
    }

    /// Force a re-render on the next frame (used when an active upstream texture updated in place).
    public func markDirty() {
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        ensureTargets()
        guard let ping, let pong else { return }

        var anySolo = false
        for i in 0..<layerCount where layerConfigs[i].solo { anySolo = true; break }

        var layersToDraw: [(texture: MTLTexture, blend: BlendMode, opacity: Float)] = []
        for i in 0..<layerCount {
            let cfg = layerConfigs[i]
            if cfg.bypass { continue }
            if anySolo && !cfg.solo { continue }
            guard cfg.opacity > 0.0001, let tex = inputs["layer\(i + 1)"] else { continue }
            layersToDraw.append((tex, cfg.blend, cfg.opacity * masterOpacity))
        }

        composite(layers: layersToDraw, preview: inputs["preview"], crossfade: crossfade, ping: ping, pong: pong, commandBuffer: commandBuffer)
        dirty = false
    }

    /// Direct composite entry point used by `ShowDeck` for dedicated Program and Preview buses.
    public func renderComposite(
        layers: [(texture: MTLTexture, blend: BlendMode, opacity: Float)],
        preview: MTLTexture? = nil,
        crossfade: Float = 0,
        commandBuffer: MTLCommandBuffer
    ) {
        ensureTargets()
        guard let ping, let pong else { return }
        composite(layers: layers, preview: preview, crossfade: crossfade, ping: ping, pong: pong, commandBuffer: commandBuffer)
        dirty = false
    }

    private func ensureTargets() {
        if ping?.width != pixels.width || ping?.height != pixels.height {
            ping = try? context.makeTarget(width: pixels.width, height: pixels.height)
            pong = try? context.makeTarget(width: pixels.width, height: pixels.height)
        }
    }

    private func composite(
        layers: [(texture: MTLTexture, blend: BlendMode, opacity: Float)],
        preview: MTLTexture?,
        crossfade: Float,
        ping: MTLTexture,
        pong: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        var current = ping
        var next = pong

        // Start with solid opaque black base canvas.
        encodeClear(into: current, commandBuffer: commandBuffer)

        for entry in layers {
            encodeBlend(base: current, over: entry.texture, into: next, mode: entry.blend.id, opacity: entry.opacity, commandBuffer: commandBuffer)
            swap(&current, &next)
        }

        let rawXF = min(max(crossfade, 0), 1)
        let xf: Float
        switch crossfaderCurve {
        case "equal_power": xf = sin(rawXF * (.pi * 0.5))
        case "cut": xf = rawXF >= 0.5 ? 1.0 : 0.0
        default: xf = rawXF
        }
        if let preview, xf > 0.0001 {
            // Shaped A/B crossfade from Program (current) to Preview.
            encodeBlend(base: current, over: preview, into: next, mode: -1, opacity: xf, commandBuffer: commandBuffer)
            swap(&current, &next)
        }

        outputTexture = current
        statusBadge = layers.isEmpty ? "no active layers" : nil
    }

    private func encodeClear(into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(clearPipeline)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeBlend(
        base: MTLTexture,
        over: MTLTexture,
        into target: MTLTexture,
        mode: Int32,
        opacity: Float,
        commandBuffer: MTLCommandBuffer
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = MixUniforms(mode: mode, opacity: min(max(opacity, 0), 1))
        enc.setRenderPipelineState(blendPipeline)
        enc.setFragmentTexture(base, index: 0)
        enc.setFragmentTexture(over, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<MixUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MixV {
        float4 position [[position]];
        float2 uv;
    };

    struct MixUniforms {
        int mode;
        float opacity;
        float pad0;
        float pad1;
    };

    vertex MixV mixVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        MixV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment float4 mixClearFS() {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    static inline float3 applyBlend(float3 b, float3 f, int mode) {
        switch (mode) {
        case 1: return min(b + f, 1.0);                                           // Add
        case 2: return 1.0 - (1.0 - b) * (1.0 - f);                               // Screen
        case 3: return b * f;                                                     // Multiply
        case 4: {                                                                 // Overlay
            float3 lo = 2.0 * b * f;
            float3 hi = 1.0 - 2.0 * (1.0 - b) * (1.0 - f);
            return mix(lo, hi, step(0.5, b));
        }
        case 5: return abs(b - f);                                                // Difference
        case 6: return min(b, f);                                                 // Darken
        case 7: return max(b, f);                                                 // Lighten
        case 8: return max(b - f, 0.0);                                           // Subtract
        case 9: return b + f - 2.0 * b * f;                                       // Exclusion
        case 10: {                                                                // Color Burn
            float3 inv = 1.0 - (1.0 - b) / max(f, float3(1e-5));
            return select(clamp(inv, 0.0, 1.0), float3(0.0), f <= 1e-5);
        }
        case 11: {                                                                // Color Dodge
            float3 res = b / max(1.0 - f, float3(1e-5));
            return select(clamp(res, 0.0, 1.0), float3(1.0), f >= 1.0 - 1e-5);
        }
        case 12: {                                                                // Soft Light (W3C)
            float3 d = select(sqrt(max(b, float3(0.0))), ((16.0 * b - 12.0) * b + 4.0) * b, b <= 0.25);
            float3 lo = b - (1.0 - 2.0 * f) * b * (1.0 - b);
            float3 hi = b + (2.0 * f - 1.0) * (d - b);
            return clamp(mix(lo, hi, step(0.5, f)), 0.0, 1.0);
        }
        case 13: {                                                                // Hard Light
            float3 lo = 2.0 * b * f;
            float3 hi = 1.0 - 2.0 * (1.0 - b) * (1.0 - f);
            return mix(lo, hi, step(0.5, f));
        }
        default: return f;                                                        // Normal
        }
    }

    fragment float4 mixBlendFS(
        MixV in [[stage_in]],
        texture2d<float> baseTex [[texture(0)]],
        texture2d<float> overTex [[texture(1)]],
        constant MixUniforms& u [[buffer(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float4 b = baseTex.sample(s, in.uv);
        float4 o = overTex.sample(s, in.uv);
        if (u.mode < 0) {
            // True A/B crossfade dissolve between base (A) and over (B)
            return saturate(mix(b, o, clamp(u.opacity, 0.0, 1.0)));
        }
        float3 fg = o.a > 0.0001 ? clamp(o.rgb / o.a, 0.0, 1.0) : float3(0.0);
        float3 blended = applyBlend(b.rgb, fg, u.mode);
        float a = clamp(u.opacity * o.a, 0.0, 1.0);
        float3 rgb = mix(b.rgb, blended, a);
        return float4(saturate(rgb), max(b.a, a));
    }
    """
}
