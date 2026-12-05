import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import KramaCore
import Metal
@preconcurrency import ScreenCaptureKit

/// Snapshot description of a desktop window available for `LiveAppNode` capture.
public struct CaptureWindowInfo: Sendable, Codable, Equatable {
    public let windowID: UInt32
    public let pid: Int32
    public let appName: String
    public let title: String
    public let width: Int
    public let height: Int
    public let isOnScreen: Bool
}

/// Captures a live macOS window via `ScreenCaptureKit` and applies optional GPU crop and
/// chroma/luma keying (KRAMA_SPEC.md Phase 5).
@MainActor
public final class LiveAppNode: NSObject, CanvasNode, StatusBadgeProviding, SCStreamOutput, SCStreamDelegate {
    public let id: NodeID
    public private(set) var targetQuery: String
    public private(set) var targetWindowID: CGWindowID?
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var textureCache: CVMetalTextureCache?
    nonisolated(unsafe) private var stream: SCStream?
    private var startingStream = false
    private let sampleQueue = DispatchQueue(label: "dev.krama.liveapp.capture")

    // Thread-safe box holding the latest ScreenCaptureKit CVPixelBuffer for zero-copy GPU import.
    private final class FrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pixelBuffer: CVPixelBuffer?
        private var dirtyFlag = false

        var hasNewFrame: Bool {
            lock.withLock { dirtyFlag }
        }

        func store(_ pb: CVPixelBuffer) {
            lock.withLock {
                pixelBuffer = pb
                dirtyFlag = true
            }
        }

        func takeDirtyFlag() {
            lock.withLock { dirtyFlag = false }
        }

        func current() -> CVPixelBuffer? {
            lock.withLock { pixelBuffer }
        }
    }
    private let frameBox = FrameBox()
    private var syntheticSource: MTLTexture?

    private var paused = false
    private var fps = 60.0
    private var showCursor = false
    private var resolutionMode = "auto"
    private var cropX = 0.0, cropY = 0.0, cropW = 1.0, cropH = 1.0
    private var keyEnable = false
    private var keyColor = "#00FF00"
    private var keyTolerance = 0.25
    private var keySoftness = 0.10
    private var dirty = true
    private var windowMinimized = false
    private var permissionDenied = false

    private struct CropKeyUniforms {
        var crop: SIMD4<Float>      // x, y, w, h
        var keyColor: SIMD4<Float>  // r, g, b, enabled
        var keyParams: SIMD4<Float> // tolerance, softness, 0, 0
    }

    private lazy var cropKeyPipeline: MTLRenderPipelineState? = {
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct CropKeyUniforms { float4 crop; float4 keyColor; float4 keyParams; };
        struct CropV { float4 position [[position]]; float2 uv; };
        vertex CropV cropKeyVS(uint vid [[vertex_id]], constant CropKeyUniforms& u [[buffer(0)]]) {
            float2 q = float2(vid & 1, vid >> 1);
            CropV o;
            o.position = float4(q.x * 2 - 1, 1 - q.y * 2, 0, 1);
            o.uv = u.crop.xy + q * u.crop.zw;
            return o;
        }
        fragment float4 cropKeyFS(CropV i [[stage_in]], texture2d<float> tex [[texture(0)]],
                                  constant CropKeyUniforms& u [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float4 c = tex.sample(s, i.uv);
            if (u.keyColor.a > 0.5) {
                float d = distance(c.rgb, u.keyColor.rgb) / 1.7320508;
                float edge0 = u.keyParams.x;
                float edge1 = edge0 + max(u.keyParams.y, 0.0001);
                float alpha = smoothstep(edge0, edge1, d);
                c.a *= alpha;
                c.rgb *= alpha;
            }
            return c;
        }
        """
        guard let lib = try? context.device.makeLibrary(source: src, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "cropKeyVS")
        d.fragmentFunction = lib.makeFunction(name: "cropKeyFS")
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private static func windowChoiceLabel(_ info: CaptureWindowInfo) -> String {
        let base = info.title.isEmpty ? info.appName : "\(info.appName) — \(info.title)"
        return "\(base) [wid:\(info.windowID)]"
    }

    private func currentWindowChoice(in windows: [CaptureWindowInfo]) -> String {
        if let wid = targetWindowID, let hit = windows.first(where: { $0.windowID == wid }) {
            return Self.windowChoiceLabel(hit)
        }
        return targetQuery.isEmpty ? "none" : targetQuery
    }

    public var paramSpecs: [ParamSpec] {
        let windows = Self.listWindows().filter { $0.pid != ProcessInfo.processInfo.processIdentifier }
        var winChoices = windows.map(Self.windowChoiceLabel)
        let curWin = currentWindowChoice(in: windows)
        if !winChoices.contains(curWin) { winChoices.insert(curWin, at: 0) }
        return [
            ParamSpec("window", .choice(winChoices), "live macOS window to capture", group: "Capture", live: false),
            ParamSpec("resolution", .choice(["auto", "native 1x", "retina 2x", "720p", "1080p"]),
                      "capture pixel scale / max target height", group: "Capture", live: false),
            ParamSpec("paused", .bool, "hold the current frame", group: "Capture"),
            ParamSpec("fps", .number(5...120), "capture frame rate", group: "Capture", live: false, step: 1),
            ParamSpec("show_cursor", .bool, "include pointer cursor in capture", group: "Capture", live: false),
            ParamSpec("crop_x", .number(0...1), "crop left edge (0 to 1)", group: "Crop"),
            ParamSpec("crop_y", .number(0...1), "crop top edge (0 to 1)", group: "Crop"),
            ParamSpec("crop_w", .number(0.05...1), "crop width fraction", group: "Crop"),
            ParamSpec("crop_h", .number(0.05...1), "crop height fraction", group: "Crop"),
            ParamSpec("key_enable", .bool, "remove matching background colour", group: "Key"),
            ParamSpec("key_color", .color, "chroma key background colour", group: "Key"),
            ParamSpec("key_tolerance", .number(0...1), "how close a pixel must be to the key colour", group: "Key"),
            ParamSpec("key_softness", .number(0...0.5), "soft fade width around the key edge", group: "Key"),
        ]
    }

    public var needsRender: Bool {
        guard !paused else { return false }
        return dirty || frameBox.hasNewFrame
    }

    public init(id: NodeID, target: String, fps: Double = 60, showCursor: Bool = false, context: RenderContext) {
        self.id = id
        self.targetQuery = target
        self.fps = min(120, max(5, fps))
        self.showCursor = showCursor
        self.context = context
        super.init()
        CVMetalTextureCacheCreate(nil, nil, context.device, nil, &textureCache)
        refreshWindowMatch()
        startCaptureIfAuthorized()
    }

    deinit {
        if let s = stream {
            stream = nil
            DispatchQueue.main.async {
                Task { try? await s.stopCapture() }
            }
        }
    }

    public static var hasScreenCapturePermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    private static let ignoredWindowApps: Set<String> = [
        "CursorUIViewService", "AutoFill", "Open and Save Panel Service",
        "UserNotificationCenter", "loginwindow", "WindowManager",
        "Dock", "Control Center", "Notification Center", "Spotlight",
    ]

    /// Lists desktop windows suitable for capture (`CGWindowList`).
    public static func listWindows() -> [CaptureWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let onScreenList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let onScreenIDs: Set<UInt32> = Set(onScreenList.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
        let candidates = list.compactMap { entry -> CaptureWindowInfo? in
            guard let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let app = entry[kCGWindowOwnerName as String] as? String
            else { return nil }
            guard pid != selfPID, !ignoredWindowApps.contains(app) else { return nil }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { return nil }
            let bounds = (entry[kCGWindowBounds as String] as? [String: Any])
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
            guard bounds.width >= 120, bounds.height >= 80 else { return nil }
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let isOnScreen = (entry["kCGWindowIsOnScreen"] as? NSNumber)?.boolValue ?? onScreenIDs.contains(wid)
            // Ignore AppKit offscreen 500x500 backing windows with no title.
            if !isOnScreen, title.isEmpty, Int(bounds.width) == 500, Int(bounds.height) == 500 {
                return nil
            }
            return CaptureWindowInfo(windowID: wid, pid: pid, appName: app, title: title,
                                     width: Int(bounds.width), height: Int(bounds.height),
                                     isOnScreen: isOnScreen)
        }
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen && !rhs.isOnScreen }
            let la = lhs.width * lhs.height, ra = rhs.width * rhs.height
            if la != ra { return la > ra }
            if lhs.title.isEmpty != rhs.title.isEmpty { return !lhs.title.isEmpty }
            if lhs.appName != rhs.appName { return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending }
            return lhs.windowID < rhs.windowID
        }
        var seen: Set<String> = []
        return sorted.filter { info in
            seen.insert("\(info.pid)|\(info.title)|\(info.width)x\(info.height)").inserted
        }
    }

    public static func matchWindow(_ query: String, in windows: [CaptureWindowInfo]) -> CaptureWindowInfo? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("pid:"), let pid = Int32(trimmed.dropFirst(4)) {
            return windows.first(where: { $0.pid == pid && $0.isOnScreen }) ?? windows.first(where: { $0.pid == pid })
        }
        if trimmed.hasPrefix("wid:") || trimmed.hasPrefix("id:"),
           let wid = UInt32(trimmed.split(separator: ":").last ?? "") {
            return windows.first(where: { $0.windowID == wid })
        }
        let lower = trimmed.lowercased()
        let qTitle = lower.hasPrefix("title:") ? String(lower.dropFirst(6)) : nil
        let qApp = lower.hasPrefix("app:") ? String(lower.dropFirst(4)) : nil
        if let qApp {
            return windows.first(where: { $0.appName.lowercased().contains(qApp) && $0.isOnScreen })
                ?? windows.first(where: { $0.appName.lowercased().contains(qApp) })
        }
        if let qTitle {
            return windows.first(where: { $0.title.lowercased().contains(qTitle) && $0.isOnScreen })
                ?? windows.first(where: { $0.title.lowercased().contains(qTitle) })
        }
        return windows.first(where: {
            ($0.title.lowercased().contains(lower) || $0.appName.lowercased().contains(lower)) && $0.isOnScreen
        }) ?? windows.first(where: {
            $0.title.lowercased().contains(lower) || $0.appName.lowercased().contains(lower)
        })
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        var restartStream = false
        switch (name, value) {
        case ("window", .string(let s)):
            if let openRange = s.range(of: "[wid:", options: .backwards),
               let closeIdx = s[openRange.upperBound...].firstIndex(of: "]"),
               let wid = UInt32(s[openRange.upperBound..<closeIdx]) {
                targetWindowID = wid
                targetQuery = "wid:\(wid)"
            } else {
                targetWindowID = nil
                targetQuery = s
            }
            restartStream = true
        case ("resolution", .string(let s)):
            resolutionMode = s
            restartStream = true
        case ("paused", .bool(let on)): paused = on
        case ("fps", .float(let v)): fps = v.clampedFinite(to: 1...120).rounded(); restartStream = true
        case ("show_cursor", .bool(let on)): showCursor = on; restartStream = true
        case ("crop_x", .float(let v)): cropX = v.clampedFinite(to: 0...0.95)
        case ("crop_y", .float(let v)): cropY = v.clampedFinite(to: 0...0.95)
        case ("crop_w", .float(let v)): cropW = v.clampedFinite(to: 0.05...1.0)
        case ("crop_h", .float(let v)): cropH = v.clampedFinite(to: 0.05...1.0)
        case ("key_enable", .bool(let on)): keyEnable = on
        case ("key_color", .string(let s)): keyColor = s
        case ("key_tolerance", .float(let v)): keyTolerance = v
        case ("key_softness", .float(let v)): keySoftness = v
        default: break
        }
        dirty = true
        if restartStream {
            if stream != nil {
                startCaptureIfAuthorized()
            } else {
                refreshWindowMatch()
                startCaptureIfAuthorized()
            }
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "window": .string(currentWindowChoice(in: Self.listWindows()))
        case "resolution": .string(resolutionMode)
        case "paused": .bool(paused)
        case "fps": .float(fps)
        case "show_cursor": .bool(showCursor)
        case "crop_x": .float(cropX)
        case "crop_y": .float(cropY)
        case "crop_w": .float(cropW)
        case "crop_h": .float(cropH)
        case "key_enable": .bool(keyEnable)
        case "key_color": .string(keyColor)
        case "key_tolerance": .float(keyTolerance)
        case "key_softness": .float(keySoftness)
        default: nil
        }
    }

    /// Injects a synthetic GPU source frame (used by tests to verify crop and chroma keying
    /// without Screen Recording prompts) and clears minimized/permission badges.
    public func setSyntheticSource(_ texture: MTLTexture) {
        syntheticSource = texture
        windowMinimized = false
        permissionDenied = false
        statusBadge = nil
        dirty = true
    }

    /// Updates minimized state explicitly (or inferred from window visibility) and holds the
    /// last captured frame with a status badge while off-screen.
    public func setWindowMinimized(_ minimized: Bool) {
        windowMinimized = minimized
        statusBadge = minimized ? "paused: window minimized" : nil
    }

    private func refreshWindowMatch() {
        let windows = Self.listWindows()
        if let hit = Self.matchWindow(targetQuery, in: windows) {
            targetWindowID = hit.windowID
            windowMinimized = false
            statusBadge = "connecting capture: \(hit.appName)"
        } else if !targetQuery.isEmpty && syntheticSource == nil {
            statusBadge = "waiting for window: \(targetQuery)"
        }
    }

    private func startCaptureIfAuthorized() {
        guard syntheticSource == nil, !startingStream else { return }
        guard CGPreflightScreenCaptureAccess() else {
            permissionDenied = true
            statusBadge = "permission needed: Screen Recording"
            return
        }
        permissionDenied = false
        startingStream = true
        let wid = targetWindowID
        let query = targetQuery
        let targetFPS = fps
        let showPtr = showCursor
        Task { @MainActor [weak self] in
            defer { self?.startingStream = false }
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let valid = content.windows
                    .filter { $0.windowLayer == 0 && $0.frame.width >= 120 && $0.frame.height >= 80 }
                    .sorted { ($0.frame.width * $0.frame.height) > ($1.frame.width * $1.frame.height) }
                let match: SCWindow?
                if let wid, let byID = valid.first(where: { $0.windowID == wid }) {
                    match = byID
                } else {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = trimmed.lowercased()
                    if lower.hasPrefix("pid:"), let pid = Int32(lower.dropFirst(4)) {
                        match = valid.first(where: { $0.owningApplication?.processID == pid })
                    } else if lower.hasPrefix("app:") {
                        let q = String(lower.dropFirst(4))
                        match = valid.first(where: { ($0.owningApplication?.applicationName ?? "").lowercased().contains(q) })
                    } else if lower.hasPrefix("title:") {
                        let q = String(lower.dropFirst(6))
                        match = valid.first(where: { ($0.title ?? "").lowercased().contains(q) })
                    } else {
                        match = valid.first(where: {
                            ($0.title ?? "").lowercased().contains(lower) ||
                            ($0.owningApplication?.applicationName ?? "").lowercased().contains(lower)
                        })
                    }
                }
                guard let window = match else {
                    self.statusBadge = "waiting for window: \(query)"
                    return
                }
                self.targetWindowID = window.windowID
                self.windowMinimized = false
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let cfg = SCStreamConfiguration()
                let winAspect = max(0.1, window.frame.width / max(1, window.frame.height))
                let screenScale = NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })?.backingScaleFactor
                    ?? NSScreen.main?.backingScaleFactor ?? 1.0
                let (capW, capH): (Int, Int) = {
                    switch self.resolutionMode {
                    case "native 1x":
                        return (max(2, Int(window.frame.width.rounded())), max(2, Int(window.frame.height.rounded())))
                    case "retina 2x":
                        return (max(2, Int((window.frame.width * 2).rounded())), max(2, Int((window.frame.height * 2).rounded())))
                    case "720p":
                        let h = 720.0
                        return (max(2, Int((h * winAspect).rounded()) & ~1), Int(h))
                    case "1080p":
                        let h = 1080.0
                        return (max(2, Int((h * winAspect).rounded()) & ~1), Int(h))
                    default: // "auto": match the window's actual screen backing scale factor
                        return (max(2, Int((window.frame.width * screenScale).rounded())),
                                max(2, Int((window.frame.height * screenScale).rounded())))
                    }
                }()
                cfg.width = capW
                cfg.height = capH
                cfg.scalesToFit = true
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: Int32(clampingRounded: targetFPS))
                cfg.showsCursor = showPtr
                if let existing = self.stream { try? await existing.stopCapture() }
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                try await s.startCapture()
                self.stream = s
                self.statusBadge = nil
            } catch {
                self.statusBadge = "capture error: \(error.localizedDescription)"
            }
        }
    }

    nonisolated public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                                   of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameBox.store(pb)
    }

    nonisolated public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.statusBadge = "paused: \(msg)"
        }
    }

    private func latestSourceTexture() -> MTLTexture? {
        if let syntheticSource { return syntheticSource }
        guard let pb = frameBox.current(), let cache = textureCache else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
              let tex = cvTex.flatMap({ CVMetalTextureGetTexture($0) })
        else { return nil }
        return tex
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        frameBox.takeDirtyFlag()
        if paused || windowMinimized { return }

        guard let source = latestSourceTexture() else {
            if stream == nil, !permissionDenied { startCaptureIfAuthorized() }
            return
        }
        if syntheticSource == nil, !windowMinimized, statusBadge != nil {
            statusBadge = nil
        }
        guard let pso = cropKeyPipeline else { return }

        let cw = max(0.05, min(1.0 - cropX, cropW))
        let ch = max(0.05, min(1.0 - cropY, cropH))
        let dstW = Int(clampingRounded: Double(source.width) * cw, to: 1...8192)
        let dstH = Int(clampingRounded: Double(source.height) * ch, to: 1...8192)
        if outputTexture == nil || outputTexture?.width != dstW || outputTexture?.height != dstH {
            outputTexture = try? context.makeTarget(width: dstW, height: dstH)
        }
        guard let dst = outputTexture else { return }

        let rgb = RGBColor(hex: keyColor) ?? RGBColor(r: 0, g: 1, b: 0)
        var u = CropKeyUniforms(
            crop: SIMD4(Float(cropX), Float(cropY), Float(cw), Float(ch)),
            keyColor: SIMD4(Float(rgb.r), Float(rgb.g), Float(rgb.b), keyEnable ? 1 : 0),
            keyParams: SIMD4(Float(keyTolerance), Float(keySoftness), 0, 0)
        )
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pso)
        enc.setVertexBytes(&u, length: MemoryLayout<CropKeyUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<CropKeyUniforms>.stride, index: 0)
        enc.setFragmentTexture(source, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }
}
