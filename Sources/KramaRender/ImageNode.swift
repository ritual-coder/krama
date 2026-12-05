import Foundation
import ImageIO
import KramaCore
import MetalKit
import UniformTypeIdentifiers

/// A still image as a GPU texture with non-destructive GPU crop, resize, and pan/zoom editing.
@MainActor
public final class ImageNode: CanvasNode, DefaultValueProviding {
    public let id: NodeID
    public let url: URL
    public private(set) var outputTexture: MTLTexture?

    private let context: RenderContext
    private let sourceTexture: MTLTexture
    private var editedTexture: MTLTexture?
    private var transformPass: MediaTransformPass?

    private var transform = MediaTransform()
    private var lockAspect = true
    private var customWidth: Int? = nil
    private var customHeight: Int? = nil
    private var dirty = false

    public var needsRender: Bool { dirty }

    /// File extensions ImageIO can read on this Mac, lowercased.
    public static let supportedExtensions: Set<String> = {
        let types = CGImageSourceCopyTypeIdentifiers() as? [String] ?? []
        return Set(types.flatMap { UTType($0)?.tags[.filenameExtension] ?? [] }.map { $0.lowercased() })
    }()

    public init(id: NodeID, url: URL, context: RenderContext) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw RenderError(description: "cannot read image \(url.path)")
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 16384,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw RenderError(description: "cannot read image \(url.path)") }
        guard image.width <= 16384, image.height <= 16384 else {
            throw RenderError(description: "image exceeds 16384px limit (\(image.width)x\(image.height))")
        }
        self.id = id
        self.url = url
        self.context = context
        // A one-time upload at load, not a per-frame copy.
        let uploaded = try MTKTextureLoader(device: context.device).newTexture(cgImage: image, options: [.SRGB: false])
        self.sourceTexture = uploaded
        self.outputTexture = uploaded
    }

    private var targetDimensions: (width: Int, height: Int) {
        let b = transform.clampedCropBounds
        let croppedW = max(16, min(4096, Int((Double(sourceTexture.width) * Double(b.u1 - b.u0)).rounded())))
        let croppedH = max(16, min(4096, Int((Double(sourceTexture.height) * Double(b.v1 - b.v0)).rounded())))
        return (customWidth ?? croppedW, customHeight ?? croppedH)
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("width", .number(16...4096), "output width in pixels", group: "Resize", step: 1),
            ParamSpec("height", .number(16...4096), "output height in pixels", group: "Resize", step: 1),
            ParamSpec("lock_aspect", .bool, "preserve aspect ratio when resizing width or height", group: "Resize"),
        ] + MediaTransform.paramSpecs
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        if transform.setParam(name, value) {
            if customWidth == nil || customHeight == nil {
                // Keep natural cropped pixel dimensions synced when no manual resize override is active.
            } else if lockAspect, let w = customWidth {
                let aspect = transform.croppedAspect(sourceWidth: sourceTexture.width, sourceHeight: sourceTexture.height)
                customHeight = max(16, min(4096, Int((Double(w) / aspect).rounded())))
            }
            dirty = true
            return
        }
        switch (name, value) {
        case ("lock_aspect", .bool(let on)):
            lockAspect = on
        case ("width", .float(let v)):
            let nextW = max(16, min(4096, Int(v.rounded())))
            customWidth = nextW
            if lockAspect {
                let aspect = transform.croppedAspect(sourceWidth: sourceTexture.width, sourceHeight: sourceTexture.height)
                customHeight = max(16, min(4096, Int((Double(nextW) / aspect).rounded())))
            } else if customHeight == nil {
                customHeight = targetDimensions.height
            }
            dirty = true
        case ("height", .float(let v)):
            let nextH = max(16, min(4096, Int(v.rounded())))
            customHeight = nextH
            if lockAspect {
                let aspect = transform.croppedAspect(sourceWidth: sourceTexture.width, sourceHeight: sourceTexture.height)
                customWidth = max(16, min(4096, Int((Double(nextH) * aspect).rounded())))
            } else if customWidth == nil {
                customWidth = targetDimensions.width
            }
            dirty = true
        default:
            break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        if let v = transform.paramValue(name) { return v }
        switch name {
        case "width": return .float(Double(targetDimensions.width))
        case "height": return .float(Double(targetDimensions.height))
        case "lock_aspect": return .bool(lockAspect)
        default: return nil
        }
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        if let v = MediaTransform.defaultValue(name) { return v }
        switch name {
        case "width": return .float(Double(min(4096, max(16, sourceTexture.width))))
        case "height": return .float(Double(min(4096, max(16, sourceTexture.height))))
        case "lock_aspect": return .bool(true)
        default: return nil
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard dirty else { return }
        dirty = false

        let size = targetDimensions
        let matchesSourceSize = size.width == sourceTexture.width && size.height == sourceTexture.height
        if transform.isIdentity && matchesSourceSize {
            outputTexture = sourceTexture
            return
        }

        if transformPass == nil {
            transformPass = try? MediaTransformPass(context: context)
        }
        guard let pass = transformPass else { return }

        if editedTexture == nil || editedTexture?.width != size.width || editedTexture?.height != size.height {
            editedTexture = try? context.makeTarget(width: size.width, height: size.height)
        }
        guard let target = editedTexture else { return }
        pass.encode(source: sourceTexture, into: target, transform: transform, commandBuffer: commandBuffer)
        outputTexture = target
    }
}
