@preconcurrency import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreText
@preconcurrency import CoreVideo
import Foundation
import KramaCore
import Metal
import os

/// Live MacBook / external / Continuity Camera input node (`AVCaptureSession` + `CVMetalTextureCache`).
/// Streams BGRA camera frames onto the GPU with zero CPU pixel copy, supports live device switching,
/// resolution presets, horizontal mirror, vertical flip, freeze/pause, and clean LED teardown on close.
@MainActor
public final class CameraInNode: CanvasNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var textureCache: CVMetalTextureCache?
    private let blitPipeline: MTLRenderPipelineState?
    private let sampler: MTLSamplerState?

    private var selectedDeviceName: String
    private var resolutionPreset: String = "720p"
    private var mirror: Bool = true
    private var flipY: Bool = false
    private var paused: Bool = false
    private var enabled: Bool = true
    private var statusMessage: String = "Starting camera…"
    private var activeDeviceTitle: String = "Auto"
    private var lastFrameSize: (w: Int, h: Int) = (0, 0)
    private var renderedRevision: UInt64 = 0
    private var dirty = true

    private struct FrameBox: @unchecked Sendable {
        var pixelBuffer: CVPixelBuffer? = nil
        var revision: UInt64 = 0
    }
    private let frameLock = OSAllocatedUnfairLock(initialState: FrameBox())

    private final class CaptureOutputDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        let frameLock: OSAllocatedUnfairLock<FrameBox>
        init(frameLock: OSAllocatedUnfairLock<FrameBox>) {
            self.frameLock = frameLock
        }
        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let rawPB = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            nonisolated(unsafe) let pb = rawPB
            frameLock.withLock { box in
                box.pixelBuffer = pb
                box.revision &+= 1
            }
        }
    }

    private let sessionQueue = DispatchQueue(label: "krama.camera.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "krama.camera.samples", qos: .userInteractive)
    private let captureDelegate: CaptureOutputDelegate
    nonisolated(unsafe) private var captureSession: AVCaptureSession?

    private struct BlitUniforms {
        var mirror: Float
        var flipY: Float
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BlitOut {
        float4 position [[position]];
        float2 uv;
    };

    struct BlitUniforms {
        float mirror;
        float flipY;
        float pad0;
        float pad1;
    };

    vertex BlitOut cameraBlitVS(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        float2 uv[3]  = { float2(0, 1),   float2(2, 1),  float2(0, -1) };
        BlitOut out;
        out.position = float4(pos[vid], 0, 1);
        out.uv = uv[vid];
        return out;
    }

    fragment float4 cameraBlitFS(
        BlitOut in [[stage_in]],
        texture2d<float> src [[texture(0)]],
        sampler samp [[sampler(0)]],
        constant BlitUniforms &u [[buffer(0)]]
    ) {
        float2 uv = in.uv;
        if (u.mirror > 0.5) uv.x = 1.0 - uv.x;
        if (u.flipY > 0.5)  uv.y = 1.0 - uv.y;
        return float4(src.sample(samp, uv).rgb, 1.0);
    }
    """

    /// Lists all connected video capture devices (MacBook FaceTime HD, Continuity Camera, USB webcams).
    public static func availableDeviceNames() -> [String] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        var seen: Set<String> = []
        var names: [String] = []
        for dev in session.devices {
            if seen.insert(dev.localizedName).inserted {
                names.append(dev.localizedName)
            }
        }
        return names
    }

    public init(id: NodeID, device: String = "Auto", context: RenderContext, startCapture: Bool = true) {
        self.id = id
        self.selectedDeviceName = device.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Auto" : device
        self.context = context
        self.captureDelegate = CaptureOutputDelegate(frameLock: frameLock)

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, context.device, nil, &cache)
        self.textureCache = cache

        if let lib = try? context.device.makeLibrary(source: Self.shaderSource, options: nil),
           let vs = lib.makeFunction(name: "cameraBlitVS"),
           let fs = lib.makeFunction(name: "cameraBlitFS") {
            let desc = MTLRenderPipelineDescriptor()
            desc.label = "KramaCameraIn.Blit"
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
            self.blitPipeline = try? context.device.makeRenderPipelineState(descriptor: desc)
        } else {
            self.blitPipeline = nil
        }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        self.sampler = context.device.makeSamplerState(descriptor: sd)

        updateBadge()
        if startCapture {
            requestPermissionAndStart()
        } else {
            statusMessage = "Camera standby"
            updateBadge()
        }
    }

    deinit {
        if let rawSess = captureSession {
            nonisolated(unsafe) let sess = rawSess
            sessionQueue.async {
                if sess.isRunning { sess.stopRunning() }
            }
        }
    }

    public func stop() {
        enabled = false
        let rawSess = captureSession
        captureSession = nil
        if let rawSess {
            nonisolated(unsafe) let sess = rawSess
            sessionQueue.async {
                if sess.isRunning { sess.stopRunning() }
            }
        }
        statusMessage = "Camera off"
        updateBadge()
        dirty = true
    }

    public var needsRender: Bool {
        if dirty || outputTexture == nil { return true }
        guard enabled, !paused else { return false }
        let rev = frameLock.withLock { $0.revision }
        return rev != renderedRevision
    }

    private func updateBadge() {
        if !enabled {
            statusBadge = "CAM · OFF"
        } else if paused {
            statusBadge = "CAM · PAUSED"
        } else if lastFrameSize.w > 0 {
            statusBadge = "CAM · \(lastFrameSize.w)×\(lastFrameSize.h)"
        } else {
            statusBadge = "CAM · \(statusMessage)"
        }
    }

    public var paramSpecs: [ParamSpec] {
        var choices = ["Auto"] + Self.availableDeviceNames()
        if !choices.contains(selectedDeviceName) { choices.append(selectedDeviceName) }
        return [
            ParamSpec("device", .choice(choices), "Camera device (MacBook built-in, Continuity Camera, or USB)", group: "Camera In"),
            ParamSpec("resolution", .choice(["720p", "1080p", "480p"]), "Capture resolution preset", group: "Camera In"),
            ParamSpec("mirror", .bool, "Mirror image horizontally (natural MacBook webcam view)", group: "Camera In"),
            ParamSpec("flip_y", .bool, "Flip image vertically", group: "Camera In"),
            ParamSpec("paused", .bool, "Freeze on the last captured camera frame", group: "Camera In"),
            ParamSpec("enabled", .bool, "Turn camera capture and hardware LED on or off", group: "Camera In"),
        ]
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("device", .string(let s)):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = trimmed.isEmpty ? "Auto" : trimmed
            guard next != selectedDeviceName else { return }
            selectedDeviceName = next
            if enabled { restartCaptureSession() }
            dirty = true
        case ("resolution", .string(let s)):
            guard ["720p", "1080p", "480p"].contains(s), s != resolutionPreset else { return }
            resolutionPreset = s
            if enabled { restartCaptureSession() }
            dirty = true
        case ("mirror", .bool(let b)):
            mirror = b
            dirty = true
        case ("flip_y", .bool(let b)):
            flipY = b
            dirty = true
        case ("paused", .bool(let b)):
            paused = b
            updateBadge()
            dirty = true
        case ("enabled", .bool(let b)):
            guard b != enabled else { return }
            enabled = b
            if b {
                requestPermissionAndStart()
            } else {
                stop()
            }
        default:
            break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "device": return .string(selectedDeviceName)
        case "resolution": return .string(resolutionPreset)
        case "mirror": return .bool(mirror)
        case "flip_y": return .bool(flipY)
        case "paused": return .bool(paused)
        case "enabled": return .bool(enabled)
        default: return nil
        }
    }

    private func requestPermissionAndStart() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            restartCaptureSession()
        case .notDetermined:
            statusMessage = "Allow camera access…"
            updateBadge()
            dirty = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    guard let self, self.enabled else { return }
                    if granted {
                        self.restartCaptureSession()
                    } else {
                        self.statusMessage = "Camera permission denied"
                        self.updateBadge()
                        self.dirty = true
                    }
                }
            }
        case .denied, .restricted:
            statusMessage = "Permission denied (System Settings → Privacy → Camera)"
            updateBadge()
            dirty = true
        @unknown default:
            statusMessage = "Camera unavailable"
            updateBadge()
            dirty = true
        }
    }

    private func restartCaptureSession() {
        let requestedDevice = selectedDeviceName
        let presetName = resolutionPreset
        nonisolated(unsafe) let oldSession = captureSession
        captureSession = nil
        let delegate = captureDelegate
        let sQueue = sampleQueue

        statusMessage = "Connecting…"
        updateBadge()
        dirty = true

        sessionQueue.async { [weak self] in
            if let old = oldSession, old.isRunning {
                old.stopRunning()
            }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video,
                position: .unspecified
            )
            let chosen: AVCaptureDevice?
            if requestedDevice.lowercased() == "auto" {
                chosen = discovery.devices.first(where: { $0.deviceType == .builtInWideAngleCamera })
                    ?? AVCaptureDevice.default(for: .video)
                    ?? discovery.devices.first
            } else {
                chosen = discovery.devices.first(where: { $0.localizedName.caseInsensitiveCompare(requestedDevice) == .orderedSame })
                    ?? discovery.devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains(requestedDevice) })
                    ?? discovery.devices.first
            }

            guard let device = chosen else {
                Task { @MainActor [weak self] in
                    self?.statusMessage = "No camera found"
                    self?.updateBadge()
                    self?.dirty = true
                }
                return
            }

            let session = AVCaptureSession()
            session.beginConfiguration()
            let preset: AVCaptureSession.Preset = switch presetName {
            case "1080p": .hd1920x1080
            case "480p": .vga640x480
            default: .hd1280x720
            }
            if session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
            } else if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    throw RenderError(description: "cannot attach camera input")
                }
                session.addInput(input)

                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
                ]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(delegate, queue: sQueue)
                guard session.canAddOutput(output) else {
                    throw RenderError(description: "cannot attach camera output")
                }
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()

                let devTitle = device.localizedName
                Task { @MainActor [weak self] in
                    guard let self else {
                        session.stopRunning()
                        return
                    }
                    if !self.enabled {
                        self.sessionQueue.async { session.stopRunning() }
                        return
                    }
                    self.captureSession = session
                    self.activeDeviceTitle = devTitle
                    self.statusMessage = devTitle
                    self.updateBadge()
                    self.dirty = true
                }
            } catch {
                session.commitConfiguration()
                let errMsg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.statusMessage = "Camera error: \(errMsg)"
                    self?.updateBadge()
                    self?.dirty = true
                }
            }
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        let box = frameLock.withLock { $0 }
        let pb = box.pixelBuffer
        let rev = box.revision

        if enabled, let pb, let cache = textureCache, let pipeline = blitPipeline, let sampler {
            if paused && outputTexture != nil && !dirty {
                return
            }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            guard w > 0, h > 0 else { return }

            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pb,
                nil,
                RenderContext.pixelFormat,
                w,
                h,
                0,
                &cvTex
            )
            if status == kCVReturnSuccess, let cvTex, let srcTex = CVMetalTextureGetTexture(cvTex) {
                if outputTexture == nil || outputTexture?.width != w || outputTexture?.height != h {
                    outputTexture = try? context.makeTarget(width: w, height: h)
                }
                guard let dst = outputTexture else { return }
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = dst
                rpd.colorAttachments[0].loadAction = .dontCare
                rpd.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                    var u = BlitUniforms(mirror: mirror ? 1.0 : 0.0, flipY: flipY ? 1.0 : 0.0)
                    enc.setRenderPipelineState(pipeline)
                    enc.setFragmentTexture(srcTex, index: 0)
                    enc.setFragmentSamplerState(sampler, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<BlitUniforms>.size, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }
                renderedRevision = rev
                dirty = false
                if lastFrameSize != (w, h) {
                    lastFrameSize = (w, h)
                    updateBadge()
                }
                return
            }
        }

        // Render informative status card while awaiting frames / permission / disabled
        guard dirty || outputTexture == nil else { return }
        dirty = false
        renderStatusCard()
    }

    private func renderStatusCard() {
        let w = 640, h = 360
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info
        ), let data = ctx.data else { return }

        ctx.setFillColor(red: 0.055, green: 0.065, blue: 0.085, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Subtle viewfinder frame
        ctx.setStrokeColor(red: 0.22, green: 0.30, blue: 0.40, alpha: 0.9)
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: 24, y: 24, width: w - 48, height: h - 48))

        let titleFont = CTFontCreateUIFontForLanguage(.system, 16, nil) ?? CTFontCreateWithName("Menlo-Bold" as CFString, 16, nil)
        let subFont = CTFontCreateWithName("Menlo" as CFString, 12, nil)
        drawText("MACBOOK CAMERA IN", at: CGPoint(x: 42, y: CGFloat(h) * 0.56), font: titleFont,
                 color: NSColor(srgbRed: 0.45, green: 0.82, blue: 1.0, alpha: 1), in: ctx)
        drawText(statusMessage, at: CGPoint(x: 42, y: CGFloat(h) * 0.44), font: subFont,
                 color: NSColor(srgbRed: 0.72, green: 0.76, blue: 0.84, alpha: 1), in: ctx)

        if outputTexture == nil || outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        outputTexture?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
    }

    private func drawText(_ text: String, at origin: CGPoint, font: CTFont, color: NSColor, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }
}
