import Foundation
import KramaCore
import Metal

/// Shared GPU crop and pan/zoom transform state + Metal pass used by `ImageNode` and `VideoNode`.
public struct MediaTransform: Equatable, Sendable {
    public var cropLeft: Double = 0
    public var cropRight: Double = 0
    public var cropTop: Double = 0
    public var cropBottom: Double = 0
    public var zoom: Double = 1
    public var panX: Double = 0
    public var panY: Double = 0

    public init() {}

    /// True when no crop, zoom, or pan adjustment is active.
    public var isIdentity: Bool {
        abs(cropLeft) < 0.0005 && abs(cropRight) < 0.0005
            && abs(cropTop) < 0.0005 && abs(cropBottom) < 0.0005
            && abs(zoom - 1.0) < 0.0005
            && abs(panX) < 0.0005 && abs(panY) < 0.0005
    }

    /// Clamped normalized source bounds `(u0, v0, u1, v1)`.
    public var clampedCropBounds: (u0: Float, v0: Float, u1: Float, v1: Float) {
        let u0 = min(max(cropLeft, 0), 0.95)
        let u1 = max(u0 + 0.05, min(1.0, 1.0 - max(cropRight, 0)))
        let v0 = min(max(cropTop, 0), 0.95)
        let v1 = max(v0 + 0.05, min(1.0, 1.0 - max(cropBottom, 0)))
        return (Float(u0), Float(v0), Float(u1), Float(v1))
    }

    /// Pixel aspect ratio of the cropped region when source dimensions are `(width, height)`.
    public func croppedAspect(sourceWidth: Int, sourceHeight: Int) -> Double {
        let b = clampedCropBounds
        let w = max(1.0, Double(sourceWidth) * Double(b.u1 - b.u0))
        let h = max(1.0, Double(sourceHeight) * Double(b.v1 - b.v0))
        return w / h
    }

    public static let paramSpecs: [ParamSpec] = [
        ParamSpec("crop_left", .number(0...0.95), "crop fraction from left edge", group: "Crop"),
        ParamSpec("crop_right", .number(0...0.95), "crop fraction from right edge", group: "Crop"),
        ParamSpec("crop_top", .number(0...0.95), "crop fraction from top edge", group: "Crop"),
        ParamSpec("crop_bottom", .number(0...0.95), "crop fraction from bottom edge", group: "Crop"),
        ParamSpec("zoom", .number(0.25...8.0), "zoom scale inside the frame (1 is 100%)", group: "Pan & Zoom"),
        ParamSpec("pan_x", .number(-1...1), "horizontal pan offset", group: "Pan & Zoom"),
        ParamSpec("pan_y", .number(-1...1), "vertical pan offset", group: "Pan & Zoom"),
    ]

    public mutating func setParam(_ name: String, _ value: ParamValue) -> Bool {
        guard case .float(let v) = value else { return false }
        switch name {
        case "crop_left":
            cropLeft = min(max(v, 0), 0.95)
            if cropLeft + cropRight > 0.95 { cropRight = max(0, 0.95 - cropLeft) }
            return true
        case "crop_right":
            cropRight = min(max(v, 0), 0.95)
            if cropLeft + cropRight > 0.95 { cropLeft = max(0, 0.95 - cropRight) }
            return true
        case "crop_top":
            cropTop = min(max(v, 0), 0.95)
            if cropTop + cropBottom > 0.95 { cropBottom = max(0, 0.95 - cropTop) }
            return true
        case "crop_bottom":
            cropBottom = min(max(v, 0), 0.95)
            if cropTop + cropBottom > 0.95 { cropTop = max(0, 0.95 - cropBottom) }
            return true
        case "zoom":
            zoom = min(max(v, 0.25), 8.0)
            return true
        case "pan_x":
            panX = min(max(v, -1), 1)
            return true
        case "pan_y":
            panY = min(max(v, -1), 1)
            return true
        default:
            return false
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "crop_left": .float(cropLeft)
        case "crop_right": .float(cropRight)
        case "crop_top": .float(cropTop)
        case "crop_bottom": .float(cropBottom)
        case "zoom": .float(zoom)
        case "pan_x": .float(panX)
        case "pan_y": .float(panY)
        default: nil
        }
    }

    public static func defaultValue(_ name: String) -> ParamValue? {
        switch name {
        case "crop_left", "crop_right", "crop_top", "crop_bottom", "pan_x", "pan_y": .float(0)
        case "zoom": .float(1)
        default: nil
        }
    }
}

/// Optional default lookup for nodes whose defaults depend on loaded media metadata.
@MainActor
public protocol DefaultValueProviding: CanvasNode {
    func defaultValue(_ name: String) -> ParamValue?
}

@MainActor
final class MediaTransformPass {
    private struct Uniforms {
        var bounds: SIMD4<Float>     // u0, v0, u1, v1
        var transform: SIMD4<Float>  // zoom, panX, panY, unused
    }

    private let pipeline: MTLRenderPipelineState

    init(context: RenderContext) throws {
        let lib = try context.device.makeLibrary(source: Self.metalSource, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "mediaTransformVS")
        d.fragmentFunction = lib.makeFunction(name: "mediaTransformFS")
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        pipeline = try context.device.makeRenderPipelineState(descriptor: d)
    }

    func encode(
        source: MTLTexture,
        into target: MTLTexture,
        transform: MediaTransform,
        commandBuffer: MTLCommandBuffer
    ) {
        let b = transform.clampedCropBounds
        var u = Uniforms(
            bounds: SIMD4(b.u0, b.v0, b.u1, b.v1),
            transform: SIMD4(Float(max(0.25, transform.zoom)), Float(transform.panX), Float(transform.panY), 0)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentTexture(source, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct Uniforms { float4 bounds; float4 transform; };
    struct OutV { float4 position [[position]]; float2 uv; };

    vertex OutV mediaTransformVS(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]]) {
        const float2 corners[4] = { {0, 0}, {1, 0}, {0, 1}, {1, 1} };
        float2 q = corners[vid];
        float2 minB = u.bounds.xy;
        float2 maxB = u.bounds.zw;
        float2 center = 0.5 * (minB + maxB);
        float2 span = max(float2(0.05), maxB - minB);
        float zoom = max(0.25, u.transform.x);
        float2 pan = u.transform.yz;

        OutV o;
        o.position = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
        o.uv = center + ((q - 0.5) / zoom - pan * 0.5) * span;
        return o;
    }

    fragment float4 mediaTransformFS(OutV i [[stage_in]],
                                     texture2d<float> tex [[texture(0)]],
                                     constant Uniforms& u [[buffer(0)]]) {
        float2 minB = u.bounds.xy;
        float2 maxB = u.bounds.zw;
        if (i.uv.x < minB.x || i.uv.x > maxB.x || i.uv.y < minB.y || i.uv.y > maxB.y) {
            return float4(0.0, 0.0, 0.0, 1.0);
        }
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return tex.sample(s, i.uv);
    }
    """
}
