import Foundation
import KramaCore
import Metal
import simd

/// 2D GPU **Transform** node (`transform`) in the Patchbay **Texture** category.
/// Applies a single aspect-correct 3×3 inverse UV affine matrix in a 16-bit float (`rgba16Float`)
/// Metal fragment shader with hardware sampler edge modes (`Transparent`, `Clamp`, `Tile`, `Mirror`).
@MainActor
public final class Transform2DNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in"]

    public enum EdgeMode: String, CaseIterable, Sendable {
        case transparent = "Transparent"
        case clamp = "Clamp"
        case tile = "Tile"
        case mirror = "Mirror"

        var rawID: Int32 {
            switch self {
            case .transparent: 0
            case .clamp: 1
            case .tile: 2
            case .mirror: 3
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "translate_x": .float(0.0),
        "translate_y": .float(0.0),
        "rotate": .float(0.0),
        "scale": .float(1.0),
        "scale_x": .float(1.0),
        "scale_y": .float(1.0),
        "pivot_x": .float(0.5),
        "pivot_y": .float(0.5),
        "flip_x": .bool(false),
        "flip_y": .bool(false),
        "edge_mode": .string(EdgeMode.transparent.rawValue),
        "bg_color": .string("#00000000"),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var translateX: Double = 0.0
    private var translateY: Double = 0.0
    private var rotateDeg: Double = 0.0
    private var scale: Double = 1.0
    private var scaleX: Double = 1.0
    private var scaleY: Double = 1.0
    private var pivotX: Double = 0.5
    private var pivotY: Double = 0.5
    private var flipX: Bool = false
    private var flipY: Bool = false
    private var edgeMode: EdgeMode = .transparent
    private var bgColorHex: String = "#00000000"

    private struct TransformUniforms {
        var invMatrix: simd_float3x3
        var bgColor: SIMD4<Float>
        var edgeMode: Int32
        var hasSrc: Int32
        var pad0: Int32 = 0
        var pad1: Int32 = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "transformVS"),
              let fs = lib.makeFunction(name: "transformFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaTransform2D.Pipeline"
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
            statusBadge = edgeMode.rawValue
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("translate_x", .number(-2.0...2.0), "Horizontal translation in UV units", group: "Transform", step: 0.005, unbounded: true),
            ParamSpec("translate_y", .number(-2.0...2.0), "Vertical translation in UV units", group: "Transform", step: 0.005, unbounded: true),
            ParamSpec("rotate", .number(-360.0...360.0), "Rotation in degrees around pivot", group: "Transform", step: 0.5, unbounded: true),
            ParamSpec("scale", .number(0.05...10.0), "Uniform scale multiplier", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_x", .number(0.05...10.0), "Horizontal scale multiplier", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_y", .number(0.05...10.0), "Vertical scale multiplier", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pivot_x", .number(0.0...1.0), "Horizontal transform pivot (0.5 = center)", group: "Transform", step: 0.01),
            ParamSpec("pivot_y", .number(0.0...1.0), "Vertical transform pivot (0.5 = center)", group: "Transform", step: 0.01),
            ParamSpec("flip_x", .bool, "Mirror horizontally around pivot", group: "Transform"),
            ParamSpec("flip_y", .bool, "Mirror vertically around pivot", group: "Transform"),
            ParamSpec("edge_mode", .choice(EdgeMode.allCases.map(\.rawValue)), "Edge sampling mode (Transparent, Clamp, Tile, Mirror)", group: "Edges"),
            ParamSpec("bg_color", .color, "Background color behind transparent / out-of-bounds areas", group: "Edges"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "translate_x": .float(translateX)
        case "translate_y": .float(translateY)
        case "rotate": .float(rotateDeg)
        case "scale": .float(scale)
        case "scale_x": .float(scaleX)
        case "scale_y": .float(scaleY)
        case "pivot_x": .float(pivotX)
        case "pivot_y": .float(pivotY)
        case "flip_x": .bool(flipX)
        case "flip_y": .bool(flipY)
        case "edge_mode": .string(edgeMode.rawValue)
        case "bg_color": .string(bgColorHex)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("translate_x", .float(let v)) where v.isFinite: translateX = v
        case ("translate_y", .float(let v)) where v.isFinite: translateY = v
        case ("rotate", .float(let v)) where v.isFinite: rotateDeg = v
        case ("scale", .float(let v)) where v.isFinite: scale = max(abs(v), 0.001)
        case ("scale_x", .float(let v)) where v.isFinite: scaleX = max(abs(v), 0.001)
        case ("scale_y", .float(let v)) where v.isFinite: scaleY = max(abs(v), 0.001)
        case ("pivot_x", .float(let v)) where v.isFinite: pivotX = min(max(v, -2.0), 3.0)
        case ("pivot_y", .float(let v)) where v.isFinite: pivotY = min(max(v, -2.0), 3.0)
        case ("flip_x", .bool(let b)): flipX = b
        case ("flip_y", .bool(let b)): flipY = b
        case ("edge_mode", .string(let s)):
            guard let next = EdgeMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            edgeMode = next
        case ("bg_color", .string(let s)):
            guard let c = RGBColor(hex: s) else { return }
            bgColorHex = c.hex
        default:
            return
        }
        updateStatusBadge()
        dirty = true
    }

    private func buildInverseUVMatrix(aspect: Float) -> simd_float3x3 {
        let a = max(aspect, 1e-4)
        let px = Float(pivotX)
        let py = Float(pivotY)
        let tx = Float(translateX)
        let ty = Float(translateY)
        let sx = Float(max(scale * scaleX, 1e-4)) * (flipX ? -1.0 : 1.0)
        let sy = Float(max(scale * scaleY, 1e-4)) * (flipY ? -1.0 : 1.0)
        let rad = Float(-rotateDeg * .pi / 180.0)
        let cs = cos(rad)
        let sn = sin(rad)

        func matTranslate(_ x: Float, _ y: Float) -> simd_float3x3 {
            simd_float3x3(columns: (
                SIMD3(1, 0, 0),
                SIMD3(0, 1, 0),
                SIMD3(x, y, 1)
            ))
        }
        func matScale(_ x: Float, _ y: Float) -> simd_float3x3 {
            simd_float3x3(columns: (
                SIMD3(x, 0, 0),
                SIMD3(0, y, 0),
                SIMD3(0, 0, 1)
            ))
        }
        let matRot = simd_float3x3(columns: (
            SIMD3(cs, sn, 0),
            SIMD3(-sn, cs, 0),
            SIMD3(0, 0, 1)
        ))

        // Inverse of: T(+pivot + translate) * InvAspect * R(+angle) * Scale(sx, sy) * Aspect * T(-pivot)
        return matTranslate(px, py)
            * matScale(1.0 / a, 1.0)
            * matScale(1.0 / sx, 1.0 / sy)
            * matRot
            * matScale(a, 1.0)
            * matTranslate(-(px + tx), -(py + ty))
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputTexture
        let targetW = max(1, srcTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH, format: .rgba16Float)
        }
        guard let dst = outputTexture, let pso = pipeline, let fallback = fallbackBlackTex else { return }

        let bg = RGBColor(hex: bgColorHex) ?? RGBColor(r: 0, g: 0, b: 0, a: 0)
        let aspect = Float(targetW) / Float(max(1, targetH))
        var u = TransformUniforms(
            invMatrix: buildInverseUVMatrix(aspect: aspect),
            bgColor: SIMD4(Float(bg.r), Float(bg.g), Float(bg.b), Float(bg.a)),
            edgeMode: edgeMode.rawID,
            hasSrc: srcTex != nil ? 1 : 0
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaTransform2D.Pass"
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(srcTex ?? fallback, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<TransformUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct TransformV {
        float4 position [[position]];
        float2 uv;
    };

    struct TransformUniforms {
        float3x3 invMatrix;
        float4 bgColor;
        int edgeMode;
        int hasSrc;
        int pad0;
        int pad1;
    };

    vertex TransformV transformVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        TransformV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment float4 transformFS(
        TransformV in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        constant TransformUniforms &u [[buffer(0)]]
    ) {
        if (u.hasSrc == 0) {
            return float4(u.bgColor.rgb * u.bgColor.a, u.bgColor.a);
        }

        float2 uv = (u.invMatrix * float3(in.uv, 1.0)).xy;
        float4 sampled;
        if (u.edgeMode == 1) {
            constexpr sampler sClamp(address::clamp_to_edge, filter::linear);
            sampled = srcTex.sample(sClamp, uv);
        } else if (u.edgeMode == 2) {
            constexpr sampler sRepeat(address::repeat, filter::linear);
            sampled = srcTex.sample(sRepeat, uv);
        } else if (u.edgeMode == 3) {
            constexpr sampler sMirror(address::mirrored_repeat, filter::linear);
            sampled = srcTex.sample(sMirror, uv);
        } else {
            constexpr sampler sZero(address::clamp_to_zero, filter::linear);
            sampled = srcTex.sample(sZero, uv);
        }

        if (u.bgColor.a > 1e-4) {
            float3 bgPremul = u.bgColor.rgb * u.bgColor.a;
            float outA = sampled.a + u.bgColor.a * (1.0 - sampled.a);
            float3 outRGB = sampled.rgb + bgPremul * (1.0 - sampled.a);
            return float4(outRGB, outA);
        }
        return sampled;
    }
    """
}
