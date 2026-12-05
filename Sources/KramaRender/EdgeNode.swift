import Foundation
import KramaCore
import Metal
import MetalPerformanceShaders
import simd

/// 2D GPU **Edge** detection node (`edge`) in the Patchbay **Texture** category.
/// Runs Apple's GPU-tuned `MPSImageSobel` into a 16-bit float luminance gradient buffer,
/// then styles and optionally overlays edges over the source texture in `rgba16Float`.
@MainActor
public final class EdgeNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in"]

    public enum EdgeMode: String, CaseIterable, Sendable {
        case clamp = "Clamp"
        case zero = "Zero"

        var mpsEdgeMode: MPSImageEdgeMode {
            switch self {
            case .clamp: .clamp
            case .zero: .zero
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "gain": .float(1.5),
        "threshold": .float(0.0),
        "color": .string("#FFFFFF"),
        "bg_color": .string("#000000"),
        "transparent_bg": .bool(false),
        "overlay": .float(0.0),
        "invert": .bool(false),
        "edge_mode": .string(EdgeMode.clamp.rawValue),
    ]

    private struct Uniforms {
        var edgeColor: SIMD4<Float>
        var bgColor: SIMD4<Float>
        var gain: Float
        var threshold: Float
        var overlay: Float
        var transparentBg: Float
        var invert: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var sobelTexture: MTLTexture?
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var gain: Double = 1.5
    private var threshold: Double = 0.0
    private var edgeColor: RGBColor = RGBColor(r: 1, g: 1, b: 1, a: 1)
    private var bgColor: RGBColor = RGBColor(r: 0, g: 0, b: 0, a: 1)
    private var transparentBg: Bool = false
    private var overlay: Double = 0.0
    private var invert: Bool = false
    private var edgeMode: EdgeMode = .clamp

    private var cachedSobel: MPSImageSobel?
    private var cachedEdgeMode: EdgeMode = .clamp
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
        let next = textures["in"]
        guard next !== inputTexture else { return }
        inputTexture = next
        updateStatusBadge()
        dirty = true
    }

    private func updateStatusBadge() {
        if inputTexture == nil {
            statusBadge = "connect in"
        } else {
            statusBadge = String(format: "Sobel ×%.1f", gain)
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

    private static func makeSobelBuffer(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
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

        struct EdgeUniforms {
            float4 edgeColor;
            float4 bgColor;
            float gain;
            float threshold;
            float overlay;
            float transparentBg;
            float invert;
            float pad0;
            float pad1;
            float pad2;
        };

        vertex VOut edgeVert(uint vid [[vertex_id]]) {
            float2 pos[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            VOut o;
            o.pos = float4(pos[vid], 0, 1);
            o.uv = float2((pos[vid].x + 1.0) * 0.5, (1.0 - pos[vid].y) * 0.5);
            return o;
        }

        fragment float4 edgeFrag(
            VOut in [[stage_in]],
            texture2d<float> sobelTex [[texture(0)]],
            texture2d<float> srcTex [[texture(1)]],
            constant EdgeUniforms& u [[buffer(0)]]
        ) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float mag = sobelTex.sample(s, in.uv).r;
            float e = max(0.0, mag - u.threshold) * u.gain;
            float m = clamp(e, 0.0, 1.0);
            if (u.invert > 0.5) {
                m = 1.0 - m;
            }

            if (u.overlay > 0.001) {
                float4 src = srcTex.sample(s, in.uv);
                float k = clamp(m * u.overlay, 0.0, 1.0);
                float3 rgb = mix(src.rgb, u.edgeColor.rgb, k);
                float a = max(src.a, k);
                return float4(rgb, a);
            }

            if (u.transparentBg > 0.5) {
                return float4(u.edgeColor.rgb * m, m);
            }
            float3 rgb = mix(u.bgColor.rgb, u.edgeColor.rgb, m);
            return float4(rgb, 1.0);
        }
        """
        guard let lib = try? device.makeLibrary(source: source, options: nil),
              let vf = lib.makeFunction(name: "edgeVert"),
              let ff = lib.makeFunction(name: "edgeFrag") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("gain", .number(0.0...10.0), "edge strength multiplier", group: "Edge", step: 0.05),
            ParamSpec("threshold", .number(0.0...1.0), "suppress gradients below this magnitude", group: "Edge", step: 0.01),
            ParamSpec("color", .color, "edge stroke color", group: "Style"),
            ParamSpec("bg_color", .color, "background color (when transparent_bg is off)", group: "Style"),
            ParamSpec("transparent_bg", .bool, "output alpha-cutout edges for compositing over other layers", group: "Style"),
            ParamSpec("overlay", .number(0.0...1.0), "blend detected edges directly over the original input image", group: "Style", step: 0.01),
            ParamSpec("invert", .bool, "invert edge mask (e.g. dark ink lines on bright background)", group: "Style"),
            ParamSpec("edge_mode", .choice(EdgeMode.allCases.map(\.rawValue)), "MPS Sobel border handling (Clamp or Zero)", group: "Edge"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "gain": .float(gain)
        case "threshold": .float(threshold)
        case "color": .string(edgeColor.hex)
        case "bg_color": .string(bgColor.hex)
        case "transparent_bg": .bool(transparentBg)
        case "overlay": .float(overlay)
        case "invert": .bool(invert)
        case "edge_mode": .string(edgeMode.rawValue)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("gain", .float(let v)) where v.isFinite:
            gain = min(max(v, 0.0), 50.0)
        case ("threshold", .float(let v)) where v.isFinite:
            threshold = min(max(v, 0.0), 4.0)
        case ("color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            edgeColor = c
        case ("bg_color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            bgColor = c
        case ("transparent_bg", .bool(let b)):
            transparentBg = b
        case ("overlay", .float(let v)) where v.isFinite:
            overlay = min(max(v, 0.0), 1.0)
        case ("invert", .bool(let b)):
            invert = b
        case ("edge_mode", .string(let s)):
            guard let next = EdgeMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            edgeMode = next
        default:
            return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputTexture
        let targetW = max(1, srcTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = Self.makeTarget(device: context.device, width: targetW, height: targetH)
        }
        if sobelTexture == nil || sobelTexture?.width != targetW || sobelTexture?.height != targetH {
            sobelTexture = Self.makeSobelBuffer(device: context.device, width: targetW, height: targetH)
        }
        guard let dst = outputTexture else { return }

        guard let src = srcTex, let sobelDst = sobelTexture, let pipe = pipeline else {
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

        // 1. Apple GPU-tuned MPSImageSobel -> single-channel r16Float edge magnitude
        let kernel: MPSImageSobel
        if let existing = cachedSobel, cachedEdgeMode == edgeMode {
            kernel = existing
        } else {
            let created = MPSImageSobel(device: context.device)
            created.edgeMode = edgeMode.mpsEdgeMode
            cachedSobel = created
            cachedEdgeMode = edgeMode
            kernel = created
        }
        kernel.encode(commandBuffer: commandBuffer, sourceTexture: src, destinationTexture: sobelDst)

        // 2. Style, threshold, tint, and optionally overlay onto rgba16Float output
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(sobelDst, index: 0)
        enc.setFragmentTexture(src, index: 1)
        var u = Uniforms(
            edgeColor: SIMD4<Float>(Float(edgeColor.r), Float(edgeColor.g), Float(edgeColor.b), Float(edgeColor.a)),
            bgColor: SIMD4<Float>(Float(bgColor.r), Float(bgColor.g), Float(bgColor.b), Float(bgColor.a)),
            gain: Float(gain),
            threshold: Float(threshold),
            overlay: Float(overlay),
            transparentBg: transparentBg ? 1.0 : 0.0,
            invert: invert ? 1.0 : 0.0
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
