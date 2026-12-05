import CoreVideo
import Foundation
import IOSurface
import Metal

/// Allocates and imports zero-copy GPU textures backed by `IOSurface` (`surfaceID`), used for
/// cross-process frame sharing and Syphon/capture interop (KRAMA_SPEC.md section 5.4 / Phase 5).
public final class IOSurfaceBroker: @unchecked Sendable {
    public struct SharedSurface: @unchecked Sendable {
        public let surface: IOSurfaceRef
        public let surfaceID: IOSurfaceID
        public let texture: MTLTexture
        public let width: Int
        public let height: Int
    }

    public let device: MTLDevice

    public init(device: MTLDevice) {
        self.device = device
    }

    /// Creates a new `IOSurface`-backed `MTLTexture` (BGRA8 by default) and returns both the
    /// underlying surface ID and the zero-copy Metal texture.
    public func makeSurface(width: Int, height: Int, pixelFormat: MTLPixelFormat = .bgra8Unorm) -> SharedSurface? {
        let w = max(1, width), h = max(1, height)
        let bytesPerElement = 4
        let bytesPerRow = ((w * bytesPerElement + 15) / 16) * 16
        let allocSize = bytesPerRow * h
        let props: [String: Any] = [
            kIOSurfaceWidth as String: w,
            kIOSurfaceHeight as String: h,
            kIOSurfaceBytesPerElement as String: bytesPerElement,
            kIOSurfaceBytesPerRow as String: bytesPerRow,
            kIOSurfaceAllocSize as String: allocSize,
            kIOSurfacePixelFormat as String: UInt32(kCVPixelFormatType_32BGRA),
        ]
        guard let surface = IOSurfaceCreate(props as CFDictionary) else { return nil }
        guard let texture = wrap(surface: surface, pixelFormat: pixelFormat) else { return nil }
        return SharedSurface(surface: surface, surfaceID: IOSurfaceGetID(surface),
                             texture: texture, width: w, height: h)
    }

    /// Resolves an existing `IOSurfaceID` into a zero-copy `MTLTexture` referencing plane 0.
    public func lookupTexture(surfaceID: IOSurfaceID, pixelFormat: MTLPixelFormat = .bgra8Unorm) -> MTLTexture? {
        guard let surface = IOSurfaceLookup(surfaceID) else { return nil }
        return wrap(surface: surface, pixelFormat: pixelFormat)
    }

    private func wrap(surface: IOSurfaceRef, pixelFormat: MTLPixelFormat) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(1, IOSurfaceGetWidth(surface)),
            height: max(1, IOSurfaceGetHeight(surface)),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc, iosurface: surface, plane: 0)
    }
}
