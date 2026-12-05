import Foundation
import KramaCore
import Metal
import MetalPerformanceShaders

/// 2D GPU Gaussian **Blur** node (`blur`) in the Patchbay **Texture** category.
/// Backed directly by Apple's GPU-tuned `MPSImageGaussianBlur` in 16-bit float (`rgba16Float`)
/// so any blur radius runs at full Metal Performance Shaders speed while preserving HDR headroom.
@MainActor
public final class BlurNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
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
        "radius": .float(8.0),
        "edge_mode": .string(EdgeMode.clamp.rawValue),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var radius: Double = 8.0
    private var edgeMode: EdgeMode = .clamp

    // Cached MPS kernels so weights are only rebuilt when sigma/edgeMode changes
    private var cachedKernel: MPSImageGaussianBlur?
    private var cachedSigma: Float = -1
    private var cachedEdgeMode: EdgeMode = .clamp
    private lazy var copyConversion: MPSImageConversion = MPSImageConversion(
        device: context.device,
        srcAlpha: .premultiplied,
        destAlpha: .premultiplied,
        backgroundColor: nil,
        conversionInfo: nil
    )

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = Self.makeBlurTarget(device: context.device, width: defaultSize.width, height: defaultSize.height)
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
            statusBadge = String(format: "MPS σ=%.1f", radius)
        }
    }

    private static func makeBlurTarget(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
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

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("radius", .number(0.0...150.0), "Gaussian blur sigma radius in pixels (0 = pass-through)", group: "Blur", step: 0.25),
            ParamSpec("edge_mode", .choice(EdgeMode.allCases.map(\.rawValue)), "MPS edge boundary handling (Clamp or Zero)", group: "Blur"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "radius": .float(radius)
        case "edge_mode": .string(edgeMode.rawValue)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("radius", .float(let v)) where v.isFinite:
            radius = min(max(v, 0.0), 300.0)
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
            outputTexture = Self.makeBlurTarget(device: context.device, width: targetW, height: targetH)
        }
        guard let dst = outputTexture else { return }

        guard let src = srcTex else {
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

        let sigma = Float(radius)
        if sigma <= 0.001 {
            if src.pixelFormat == dst.pixelFormat && src.width == dst.width && src.height == dst.height,
               let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(
                    from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                    sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
                    to: dst, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin()
                )
                blit.endEncoding()
            } else {
                copyConversion.encode(commandBuffer: commandBuffer, sourceTexture: src, destinationTexture: dst)
            }
            return
        }

        let kernel: MPSImageGaussianBlur
        if let existing = cachedKernel, abs(cachedSigma - sigma) < 1e-4, cachedEdgeMode == edgeMode {
            kernel = existing
        } else {
            let created = MPSImageGaussianBlur(device: context.device, sigma: sigma)
            created.edgeMode = edgeMode.mpsEdgeMode
            cachedKernel = created
            cachedSigma = sigma
            cachedEdgeMode = edgeMode
            kernel = created
        }

        kernel.encode(commandBuffer: commandBuffer, sourceTexture: src, destinationTexture: dst)
    }
}
