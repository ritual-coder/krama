import Foundation
import KramaCore
import Metal

/// Solid RGBA GPU texture generator in the Patchbay **Texture** category.
@MainActor
public final class ColorNode: CanvasNode, DefaultValueProviding {
    public static let defaultParams: [String: ParamValue] = [
        "color": .string("#FFFFFFFF"),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    private let context: RenderContext
    private var colorHex: String = "#FFFFFFFF"
    private let width = 512
    private let height = 512

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "colorVS"),
              let fs = lib.makeFunction(name: "colorFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: width, height: height)
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("color", .color, "Solid RGBA texture color (#RRGGBBAA)", group: "Color"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        name == "color" ? .string(colorHex) : nil
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        guard name == "color", case .string(let s) = value, let c = RGBColor(hex: s) else { return }
        colorHex = c.hex
        needsRender = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        needsRender = false
        if outputTexture == nil {
            outputTexture = try? context.makeTarget(width: width, height: height)
        }
        guard let dst = outputTexture, let pso = pipeline else { return }

        let c = RGBColor(hex: colorHex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)
        var rgba = SIMD4<Float>(Float(c.r * c.a), Float(c.g * c.a), Float(c.b * c.a), Float(c.a))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&rgba, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ColorV {
        float4 position [[position]];
    };

    vertex ColorV colorVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        ColorV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        return out;
    }

    fragment float4 colorFS(constant float4& rgba [[buffer(0)]]) {
        return rgba;
    }
    """
}
