import KramaCore
import Metal

public struct RenderError: Error, CustomStringConvertible {
    public let description: String
}

/// How a `CanvasNode`'s `outputTexture` encodes alpha when composited in Workbench or Patchbay thumbnails.
public enum OutputAlphaMode: Sendable, Equatable {
    /// Ignore the texture's alpha channel (opaque media, shaders, terminals).
    case opaque
    /// Texture carries premultiplied RGBA (`rgb * a, a`).
    case premultiplied
    /// Texture carries straight/unpremultiplied RGBA (`rgb, a`).
    case straight
}

/// The live, GPU-side counterpart of a `NodeRecord` (KRAMA_SPEC.md section 5.1).
/// Members are added as node types need them; `prepare` and `serialize` arrive with the
/// first node that has resources to load or state to save.
@MainActor
public protocol CanvasNode: AnyObject {
    var id: NodeID { get }
    /// The node's current output. Stays valid until the next `render`.
    var outputTexture: MTLTexture? { get }
    /// Alpha convention of `outputTexture` for Workbench & Patchbay preview compositing.
    var outputAlphaMode: OutputAlphaMode { get }
    /// True when `render` would change the output, so the canvas needs a new frame.
    var needsRender: Bool { get }
    /// Draw into `outputTexture` if anything changed since the last call.
    func render(_ commandBuffer: MTLCommandBuffer)

    /// Settings `krm edit` can change on this kind of node. None by default.
    var paramSpecs: [ParamSpec] { get }
    /// Apply a value already checked against `paramSpecs`.
    func setParam(_ name: String, _ value: ParamValue)
    func paramValue(_ name: String) -> ParamValue?
}

public extension CanvasNode {
    var outputAlphaMode: OutputAlphaMode { .opaque }
    var paramSpecs: [ParamSpec] { [] }
    func setParam(_ name: String, _ value: ParamValue) {}
    func paramValue(_ name: String) -> ParamValue? { nil }
}

/// A node that accepts named upstream textures (`ShaderNode`, `SyphonOutNode`, `NDIOutNode`).
@MainActor
public protocol TextureInputNode: CanvasNode {
    func setInputs(_ textures: [String: MTLTexture])
}

/// A node that publishes multiple named texture outputs (e.g. `Render3DNode` Beauty + Depth/Normal/Albedo/Emissive AOVs).
@MainActor
public protocol MultiOutputTextureNode: CanvasNode {
    func outputTexture(forPort name: String) -> MTLTexture?
}

/// A node that surfaces a live status/warning badge below its pane (minimized window,
/// missing NDI runtime, waiting for Syphon server).
@MainActor
public protocol StatusBadgeProviding: CanvasNode {
    var statusBadge: String? { get }
}

/// Device, queue and the shader library shared by everything that draws.
@MainActor
public final class RenderContext {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    public nonisolated static let pixelFormat = MTLPixelFormat.bgra8Unorm
    public nonisolated static let hdrPixelFormat = MTLPixelFormat.rgba16Float

    /// Shared 4× MSAA Satin PBR renderer used by standalone 3D node previews (`Model3DNode`, `Shape3DNode`,
    /// `CloneNode`, `Array3DNode`, `Text3DNode`), retiring the legacy custom Metal model renderer.
    public lazy var sharedSatinPreviewRenderer: SatinStageRenderer = SatinStageRenderer(
        context: self,
        sampleCount: 4,
        enableAOVs: false
    )

    /// Active tone-mapping, exposure, and bloom options inherited by 3D node preview tiles (#8).
    public var previewStageOptions = SatinStageOptions(
        shadows: true,
        ibl: true,
        studioFloor: false,
        showSkybox: false,
        tonemapMode: .aces,
        bloom: true
    )

    private nonisolated static let srgbViewLock = NSLock()
    private nonisolated(unsafe) static let srgbViewCache = NSMapTable<AnyObject, AnyObject>.weakToStrongObjects()

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError(description: "no Metal device")
        }
        self.device = device; self.queue = queue
        // Compiled from source at run time: the development Mac has no Metal Toolchain to
        // precompile with, and shader hot reload needs this path anyway (spec section 3.1).
        library = try device.makeLibrary(source: shaderSource, options: nil)
    }

    func pipeline(vertex: String, fragment: String, blend: Bool) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = Self.pixelFormat
        if blend {
            d.colorAttachments[0].isBlendingEnabled = true
            d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        }
        return try device.makeRenderPipelineState(descriptor: d)
    }

    private lazy var copyPipeline: MTLRenderPipelineState? = try? pipeline(vertex: "quadVS", fragment: "copyFS", blend: false)
    private lazy var linearOpaquePipeline: MTLRenderPipelineState? = try? pipeline(vertex: "quadVS", fragment: "quadFS", blend: false)
    private lazy var linearBlendPipeline: MTLRenderPipelineState? = try? pipeline(vertex: "quadVS", fragment: "quadFS", blend: true)

    /// Copies `source` into `target` verbatim (without colour/premult alteration), optionally
    /// flipping vertically or horizontally. Used by Syphon/NDI nodes to convert coordinate spaces.
    public func copyTexture(_ source: MTLTexture, into target: MTLTexture, flipY: Bool = false,
                            flipX: Bool = false, on commandBuffer: MTLCommandBuffer) {
        guard let pso = copyPipeline else { return }
        var u = QuadUniforms(rect: SIMD4(0, 0, 1, 1), tint: SIMD4(1, 1, 1, 1),
                             tone: SIMD4(0, 1, 1, 0),
                             flags: SIMD4(1, flipY ? 1 : 0, flipX ? 1 : 0, 0),
                             turns: SIMD4(0, 0, 1, 0))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pso)
        enc.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentTexture(source, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    /// Draws `source` onto normalized `rect` (0...1, top-left origin) inside `target` with
    /// linear filtering on the GPU; set `load: true` to composite an overlay over existing pixels.
    public func drawTexture(_ source: MTLTexture, rect: CGRect, into target: MTLTexture,
                            tint: SIMD4<Float> = SIMD4(1, 1, 1, 1), load: Bool = false,
                            on commandBuffer: MTLCommandBuffer) {
        guard let pso = load ? linearBlendPipeline : linearOpaquePipeline else { return }
        var u = QuadUniforms(
            rect: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.width), Float(rect.height)),
            tint: tint,
            tone: SIMD4(0, 1, 1, 0),
            flags: SIMD4(tint.w, 0, 0, 0),
            turns: SIMD4(0, 0, 1, 0)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = load ? .load : .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pso)
        enc.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentTexture(source, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    /// A texture a node can render into and others can sample.
    public func makeTarget(width: Int, height: Int, format: MTLPixelFormat = pixelFormat) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width),
                                                         height: max(1, height), mipmapped: false)
        switch format {
        case .bgra8Unorm, .rgba8Unorm, .bgra8Unorm_srgb, .rgba8Unorm_srgb, .rgba16Float:
            d.usage = [.renderTarget, .shaderRead, .pixelFormatView]
        default:
            d.usage = [.renderTarget, .shaderRead]
        }
        d.storageMode = .shared  // readable for snapshots (agents, tests) without a blit
        guard let texture = device.makeTexture(descriptor: d) else { throw RenderError(description: "texture allocation failed") }
        return texture
    }

    /// Returns an sRGB-decoding view for 8-bit linear-encoded Krama render targets (so Satin samples
    /// hardware sRGB→linear without double-gamma or per-frame copies). Caches one view per source texture
    /// so Satin's `StandardMaterial.setTexture` does not see a newly allocated texture object every frame.
    public static func srgbTextureView(for texture: MTLTexture) -> MTLTexture {
        guard texture.usage.contains(.pixelFormatView) else { return texture }
        let targetFormat: MTLPixelFormat
        switch texture.pixelFormat {
        case .bgra8Unorm:
            targetFormat = .bgra8Unorm_srgb
        case .rgba8Unorm:
            targetFormat = .rgba8Unorm_srgb
        default:
            return texture
        }
        srgbViewLock.lock()
        defer { srgbViewLock.unlock() }
        if let cached = srgbViewCache.object(forKey: texture as AnyObject) as? MTLTexture,
           cached.width == texture.width,
           cached.height == texture.height,
           cached.pixelFormat == targetFormat {
            return cached
        }
        guard let view = texture.makeTextureView(pixelFormat: targetFormat) else {
            return texture
        }
        srgbViewCache.setObject(view as AnyObject, forKey: texture as AnyObject)
        return view
    }

    /// Converts a single sRGB component `[0, 1]` to linear light (IEC 61966-2-1).
    public static func srgbToLinear(_ c: Float) -> Float {
        let clamped = max(c, 0.0)
        return clamped <= 0.04045 ? (clamped / 12.92) : pow((clamped + 0.055) / 1.055, 2.4)
    }

    /// Converts an sRGB RGB triple to linear light.
    public static func srgbToLinear3(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(srgbToLinear(v.x), srgbToLinear(v.y), srgbToLinear(v.z))
    }

    /// Converts an sRGB RGBA color to linear light, preserving alpha untouched.
    public static func srgbToLinear4(_ v: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(srgbToLinear(v.x), srgbToLinear(v.y), srgbToLinear(v.z), v.w)
    }
}

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

// Terminal cells: one instanced quad per cell, glyph coverage from the atlas.
struct CellIn { float2 pos; float2 uv; float4 fg; float4 bg; float4 span; };  // span.x = width in cells
struct CellUniforms { float2 grid; float2 cellUV; };
struct CellV { float4 position [[position]]; float2 uv; float4 fg; float4 bg; };

vertex CellV cellVS(uint vid [[vertex_id]], uint iid [[instance_id]],
                    const device CellIn* cells [[buffer(0)]], constant CellUniforms& u [[buffer(1)]]) {
    float2 q = float2(vid & 1, vid >> 1);
    CellIn c = cells[iid];
    float2 extent = q * float2(c.span.x, 1);
    float2 p = (c.pos + extent) / u.grid;
    CellV o;
    o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
    o.uv = c.uv + extent * u.cellUV; o.fg = c.fg; o.bg = c.bg;
    return o;
}
fragment float4 cellFS(CellV i [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
    constexpr sampler s(filter::nearest);
    return mix(i.bg, i.fg, atlas.sample(s, i.uv).r);
}

// Compositor: a node's texture on a rectangle of the canvas.
// rect  = (x, y, width, height) in canvas units 0..1, origin top-left
// tint  = colour the result is multiplied by
// tone  = (brightness -1..1, contrast, saturation, hue rotation in radians)
// flags = (alpha, source is bottom-up, mirror left-right, invert)
// turns = (quarter turns clockwise, upside down, use texture alpha, -)
struct QuadUniforms { float4 rect; float4 tint; float4 tone; float4 flags; float4 turns; };
struct QuadV { float4 position [[position]]; float2 uv; };

vertex QuadV quadVS(uint vid [[vertex_id]], constant QuadUniforms& u [[buffer(0)]]) {
    float2 q = float2(vid & 1, vid >> 1);
    float2 p = u.rect.xy + q * u.rect.zw;
    // Where on screen (d) to where in the texture (t): mirror and upside-down first, as
    // seen on screen, then the turn, then the source's own orientation.
    float2 d = q;
    if (u.flags.z > 0.5) d.x = 1 - d.x;
    if (u.turns.y > 0.5) d.y = 1 - d.y;
    int k = int(u.turns.x) & 3;
    float2 t = k == 1 ? float2(d.y, 1 - d.x) : k == 2 ? float2(1 - d.x, 1 - d.y) : k == 3 ? float2(1 - d.y, d.x) : d;
    if (u.flags.y > 0.5) t.y = 1 - t.y;
    QuadV o;
    o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
    o.uv = t;
    return o;
}
fragment float4 quadFS(QuadV i [[stage_in]], texture2d<float> tex [[texture(0)]], constant QuadUniforms& u [[buffer(0)]]) {
    constexpr sampler s(filter::linear);
    float4 t = tex.sample(s, i.uv);
    float a = u.turns.z > 0.5 ? t.a : 1;
    // premultiplied in -> straight out (blend multiplies by a); straight in -> keep rgb as-is
    float3 c = (u.turns.w > 0.5) ? t.rgb : (a > 0 ? t.rgb / a : float3(0));
    c += u.tone.x;
    c = (c - 0.5) * u.tone.y + 0.5;
    c = mix(float3(dot(c, float3(0.2126, 0.7152, 0.0722))), c, u.tone.z);
    if (u.tone.w != 0) {  // turn the colours around the grey axis
        const float3 k = float3(0.57735);
        float cs = cos(u.tone.w);
        c = c * cs + cross(k, c) * sin(u.tone.w) + k * dot(k, c) * (1 - cs);
    }
    c = mix(c, 1 - c, u.flags.w);
    c *= u.tint.rgb;
    return float4(saturate(c), u.flags.x * a * u.tint.a);
}

fragment float4 copyFS(QuadV i [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    return tex.sample(s, i.uv);
}

// Audio spectrum analyzer: 64 bars with decaying peak-hold caps, frequency-zone gradient,
// crisp dB gridlines, and subtle segmented LED texture.
struct BarsUniforms {
    float levels[64];
    float peaks[64];
    float4 lowColor;
    float4 midColor;
    float4 highColor;
    float4 bgColor;
};
fragment float4 barsFS(QuadV i [[stage_in]], constant BarsUniforms& u [[buffer(0)]]) {
    float pos = i.uv.x * 64.0;
    int band = clamp(int(pos), 0, 63);
    float bandFrac = float(band) / 63.0;
    float xInBar = fract(pos);
    float y = 1.0 - i.uv.y;  // 0 at bottom, 1 at top

    float level = clamp(u.levels[band], 0.0, 1.0);
    float peak = clamp(u.peaks[band], 0.0, 1.0);

    // Subtle dark studio background with crisp horizontal dB lines and vertical octave markers.
    float3 bg = u.bgColor.rgb;
    bool hGrid = fract(y * 5.0) < 0.035;
    bool vGrid = (band % 8 == 0) && xInBar < 0.08;
    if (hGrid || vGrid) { bg += float3(0.032, 0.042, 0.056); }

    // 3-zone frequency palette (keeps strong green channel on mids for analyzer meters).
    float3 zoneColor = bandFrac < 0.45
        ? mix(u.lowColor.rgb, u.midColor.rgb, bandFrac / 0.45)
        : mix(u.midColor.rgb, u.highColor.rgb, (bandFrac - 0.45) / 0.55);

    bool inBarCol = xInBar > 0.10 && xInBar < 0.88;
    float3 col = bg;

    if (inBarCol && y <= level) {
        // Vertical energy boost + crisp segmented micro-bars + glowing top crest.
        float heightFrac = y / max(level, 0.001);
        float seg = smoothstep(0.06, 0.22, fract(y * 36.0));
        float led = mix(0.66, 1.0, seg);
        float crest = smoothstep(0.75, 1.0, heightFrac) * 0.22;
        col = zoneColor * (0.78 + 0.30 * heightFrac) * led + float3(crest);
    } else if (inBarCol && peak > 0.025 && abs(y - peak) < 0.011) {
        // Floating peak-hold cap.
        col = mix(zoneColor, float3(0.95, 0.98, 1.0), 0.55);
    } else if (inBarCol && y < 0.014) {
        // Dim resting baseline LEDs across all 64 bands.
        col = mix(bg, zoneColor, 0.22);
    }
    return float4(saturate(col), 1.0);
}
"""
