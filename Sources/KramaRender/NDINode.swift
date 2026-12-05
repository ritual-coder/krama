import Darwin
import Foundation
import KramaCore
import Metal

/// Dynamic NDI runtime loader and in-process loopback bus (`NDILoopbackBus`).
/// Resolves `libndi.dylib` at runtime via `dlopen` so Krama never hard-links NDI or crashes
/// when NDI Runtime is absent, while surfacing clear setup guidance and supporting both
/// local same-Mac loopback and native NDIlib network/inter-app streaming (KRAMA_SPEC.md Phase 5).
@MainActor
public final class NDIRuntime {
    public static let shared = NDIRuntime()
    public static let downloadURL = "https://ndi.video/tools/"

    // C ABI structs matching NDI SDK (64-bit macOS arm64 / x86_64).
    private struct NDISendCreate {
        var p_ndi_name: UnsafePointer<CChar>?
        var p_groups: UnsafePointer<CChar>?
        var clock_video: Bool
        var clock_audio: Bool
    }

    private struct NDIFindCreate {
        var show_local_sources: Bool
        var p_groups: UnsafePointer<CChar>?
        var p_extra_ips: UnsafePointer<CChar>?
    }

    private struct NDISource {
        var p_ndi_name: UnsafePointer<CChar>?
        var p_url_address: UnsafePointer<CChar>?
    }

    private struct NDIRecvCreateV3 {
        var source_to_connect_to: NDISource
        var color_format: Int32       // 0 = BGRX_BGRA
        var bandwidth: Int32          // 100 = highest
        var allow_video_fields: Bool
        var p_ndi_recv_name: UnsafePointer<CChar>?
    }

    private struct NDIVideoFrameV2 {
        var xres: Int32
        var yres: Int32
        var FourCC: UInt32
        var frame_rate_N: Int32
        var frame_rate_D: Int32
        var picture_aspect_ratio: Float
        var frame_format_type: Int32
        var timecode: Int64
        var p_data: UnsafeMutablePointer<UInt8>?
        var line_stride_in_bytes: Int32
        var p_metadata: UnsafePointer<CChar>?
        var timestamp: Int64
    }

    private typealias InitializeFn = @convention(c) () -> Bool
    private typealias SendCreateFn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias SendDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias SendVideoV2Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    private typealias FindCreateV2Fn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias FindDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias FindGetSourcesFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?) -> UnsafeRawPointer?
    private typealias RecvCreateV3Fn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias RecvDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias RecvCaptureV2Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UInt32) -> Int32
    private typealias RecvFreeVideoV2Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void

    private static let bgraFourCC: UInt32 = 0x4152_4742  // 'BGRA'

    public private(set) var isNativeLoaded = false
    public private(set) var loadedPath: String?
    private var handle: UnsafeMutableRawPointer?
    private var finder: UnsafeMutableRawPointer?

    private var initializeFn: InitializeFn?
    private var sendCreateFn: SendCreateFn?
    private var sendDestroyFn: SendDestroyFn?
    private var sendVideoV2Fn: SendVideoV2Fn?
    private var findCreateV2Fn: FindCreateV2Fn?
    private var findDestroyFn: FindDestroyFn?
    private var findGetSourcesFn: FindGetSourcesFn?
    private var recvCreateV3Fn: RecvCreateV3Fn?
    private var recvDestroyFn: RecvDestroyFn?
    private var recvCaptureV2Fn: RecvCaptureV2Fn?
    private var recvFreeVideoV2Fn: RecvFreeVideoV2Fn?

    /// In-process zero-copy texture bus used when local `NDIOut` -> `NDIIn` pipelines run on
    /// this Mac (and as fallback when external NDI runtime is not installed).
    private var loopbackStreams: [String: MTLTexture] = [:]

    private init() {
        _ = reload(customPath: nil)
    }

    private func clearBindings() {
        if let f = finder {
            findDestroyFn?(f)
            finder = nil
        }
        initializeFn = nil
        sendCreateFn = nil
        sendDestroyFn = nil
        sendVideoV2Fn = nil
        findCreateV2Fn = nil
        findDestroyFn = nil
        findGetSourcesFn = nil
        recvCreateV3Fn = nil
        recvDestroyFn = nil
        recvCaptureV2Fn = nil
        recvFreeVideoV2Fn = nil
    }

    @discardableResult
    public func reload(customPath: String?) -> Bool {
        clearBindings()
        if let h = handle {
            dlclose(h)
            handle = nil
            isNativeLoaded = false
            loadedPath = nil
        }
        var candidates: [String] = []
        if let customPath, !customPath.trimmingCharacters(in: .whitespaces).isEmpty {
            candidates.append((customPath as NSString).expandingTildeInPath)
        }
        let env = ProcessInfo.processInfo.environment
        if let v6 = env["NDI_RUNTIME_DIR_V6"], !v6.isEmpty { candidates.append("\(v6)/libndi.dylib") }
        if let v5 = env["NDI_RUNTIME_DIR_V5"], !v5.isEmpty { candidates.append("\(v5)/libndi.dylib") }
        candidates += [
            "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
            "/usr/local/lib/libndi.dylib",
            "/opt/homebrew/lib/libndi.dylib",
            "/Library/Application Support/NewTek/NDI/libndi.dylib",
            "/Applications/TouchDesigner.app/Contents/Frameworks/libndi.dylib",
        ]
        if let apps = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") {
            for app in apps.sorted() where app.hasPrefix("TouchDesigner") && app.hasSuffix(".app") {
                let p = "/Applications/\(app)/Contents/Frameworks/libndi.dylib"
                if !candidates.contains(p) { candidates.append(p) }
            }
        }
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            if let h = dlopen(path, RTLD_NOW), resolveSymbols(from: h) {
                handle = h
                isNativeLoaded = true
                loadedPath = path
                return true
            }
        }
        return false
    }

    private func resolveSymbols(from h: UnsafeMutableRawPointer) -> Bool {
        func bind<T>(_ symbol: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(h, symbol) else { return nil }
            return unsafeBitCast(ptr, to: type)
        }
        guard let initF = bind("NDIlib_initialize", as: InitializeFn.self),
              let sendC = bind("NDIlib_send_create", as: SendCreateFn.self),
              let sendD = bind("NDIlib_send_destroy", as: SendDestroyFn.self),
              let sendV = bind("NDIlib_send_send_video_v2", as: SendVideoV2Fn.self),
              let findC = bind("NDIlib_find_create_v2", as: FindCreateV2Fn.self),
              let findD = bind("NDIlib_find_destroy", as: FindDestroyFn.self),
              let findG = bind("NDIlib_find_get_current_sources", as: FindGetSourcesFn.self),
              let recvC = bind("NDIlib_recv_create_v3", as: RecvCreateV3Fn.self),
              let recvD = bind("NDIlib_recv_destroy", as: RecvDestroyFn.self),
              let recvCap = bind("NDIlib_recv_capture_v2", as: RecvCaptureV2Fn.self),
              let recvFree = bind("NDIlib_recv_free_video_v2", as: RecvFreeVideoV2Fn.self),
              initF()
        else {
            dlclose(h)
            return false
        }
        initializeFn = initF
        sendCreateFn = sendC
        sendDestroyFn = sendD
        sendVideoV2Fn = sendV
        findCreateV2Fn = findC
        findDestroyFn = findD
        findGetSourcesFn = findG
        recvCreateV3Fn = recvC
        recvDestroyFn = recvD
        recvCaptureV2Fn = recvCap
        recvFreeVideoV2Fn = recvFree

        var desc = NDIFindCreate(show_local_sources: true, p_groups: nil, p_extra_ips: nil)
        finder = findC(&desc)
        return true
    }

    public var statusMessage: String {
        if isNativeLoaded, let path = loadedPath {
            return "NDI runtime loaded (\(path))"
        }
        return "NDI runtime not installed — download from \(Self.downloadURL)"
    }

    public func publishLoopback(name: String, texture: MTLTexture) {
        loopbackStreams[name] = texture
    }

    public func unpublishLoopback(name: String) {
        loopbackStreams.removeValue(forKey: name)
    }

    public func loopbackTexture(named name: String) -> MTLTexture? {
        if name.isEmpty { return loopbackStreams.values.first }
        if let exact = loopbackStreams[name] { return exact }
        let lower = name.lowercased()
        return loopbackStreams.first(where: { $0.key.lowercased().contains(lower) })?.value
    }

    private func discoveredNativeSources() -> [(name: String, raw: NDISource)] {
        guard isNativeLoaded, let finder, let findGetSourcesFn else { return [] }
        var count: UInt32 = 0
        guard let raw = findGetSourcesFn(finder, &count), count > 0 else { return [] }
        let buf = raw.bindMemory(to: NDISource.self, capacity: Int(count))
        var result: [(name: String, raw: NDISource)] = []
        result.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let s = buf[i]
            let name = s.p_ndi_name.map { String(cString: $0) } ?? ""
            if !name.isEmpty { result.append((name, s)) }
        }
        return result
    }

    public func availableSources() -> [String] {
        var set = Set(loopbackStreams.keys)
        for item in discoveredNativeSources() {
            set.insert(item.name)
        }
        return set.sorted()
    }

    func createSender(name: String) -> UnsafeMutableRawPointer? {
        guard isNativeLoaded, let sendCreateFn else { return nil }
        return name.withCString { cName in
            var desc = NDISendCreate(p_ndi_name: cName, p_groups: nil, clock_video: false, clock_audio: false)
            return sendCreateFn(&desc)
        }
    }

    func destroySender(_ sender: UnsafeMutableRawPointer?) {
        guard let sender else { return }
        sendDestroyFn?(sender)
    }

    func sendFrame(sender: UnsafeMutableRawPointer, bytes: UnsafeMutablePointer<UInt8>, width: Int, height: Int) {
        guard isNativeLoaded, let sendVideoV2Fn, width > 0, height > 0 else { return }
        var frame = NDIVideoFrameV2(
            xres: Int32(width),
            yres: Int32(height),
            FourCC: Self.bgraFourCC,
            frame_rate_N: 60000,
            frame_rate_D: 1000,
            picture_aspect_ratio: Float(width) / Float(height),
            frame_format_type: 1,
            timecode: Int64.max,
            p_data: bytes,
            line_stride_in_bytes: Int32(width * 4),
            p_metadata: nil,
            timestamp: 0
        )
        sendVideoV2Fn(sender, &frame)
    }

    func createReceiver(matching query: String) -> (receiver: UnsafeMutableRawPointer, matchedName: String)? {
        guard isNativeLoaded, let recvCreateV3Fn else { return nil }
        let sources = discoveredNativeSources()
        guard !sources.isEmpty else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let picked = if lower.isEmpty {
            sources.first
        } else {
            sources.first(where: { $0.name.lowercased() == lower })
                ?? sources.first(where: { $0.name.lowercased().contains(lower) })
        }
        guard let target = picked else { return nil }
        let recv = "Krama".withCString { recvName in
            var desc = NDIRecvCreateV3(
                source_to_connect_to: target.raw,
                color_format: 0,      // NDIlib_recv_color_format_BGRX_BGRA
                bandwidth: 100,       // NDIlib_recv_bandwidth_highest
                allow_video_fields: true,
                p_ndi_recv_name: recvName
            )
            return recvCreateV3Fn(&desc)
        }
        guard let recv else { return nil }
        return (recv, target.name)
    }

    func destroyReceiver(_ receiver: UnsafeMutableRawPointer?) {
        guard let receiver else { return }
        recvDestroyFn?(receiver)
    }

    func captureFrame(receiver: UnsafeMutableRawPointer, into context: RenderContext, existing: MTLTexture?) -> MTLTexture? {
        guard isNativeLoaded, let recvCaptureV2Fn else { return nil }
        var frame = NDIVideoFrameV2(
            xres: 0, yres: 0, FourCC: 0,
            frame_rate_N: 0, frame_rate_D: 0,
            picture_aspect_ratio: 0, frame_format_type: 0,
            timecode: 0, p_data: nil, line_stride_in_bytes: 0,
            p_metadata: nil, timestamp: 0
        )
        let frameType = recvCaptureV2Fn(receiver, &frame, nil, nil, 0)
        guard frameType == 1 else { return nil }  // NDIlib_frame_type_video == 1
        defer { recvFreeVideoV2Fn?(receiver, &frame) }
        guard let data = frame.p_data, frame.xres > 0, frame.yres > 0 else { return nil }
        let w = Int(frame.xres), h = Int(frame.yres)
        let tex: MTLTexture?
        if let existing, existing.width == w, existing.height == h {
            tex = existing
        } else {
            tex = try? context.makeTarget(width: w, height: h)
        }
        guard let dst = tex else { return nil }
        let bytesPerRow = frame.line_stride_in_bytes > 0 ? Int(frame.line_stride_in_bytes) : w * 4
        dst.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
        return dst
    }
}

/// Receives frames from an NDI stream (or same-Mac `NDIRuntime` loopback source).
@MainActor
public final class NDIInNode: CanvasNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var sourceName: String
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var paused = false
    private var lastSource: MTLTexture?
    private var standbyTexture: MTLTexture?
    nonisolated(unsafe) private var receiver: UnsafeMutableRawPointer?

    public var paramSpecs: [ParamSpec] {
        var choices = ["auto"]
        for name in NDIRuntime.shared.availableSources() where !choices.contains(name) {
            choices.append(name)
        }
        let current = sourceName.isEmpty ? "auto" : sourceName
        if !choices.contains(current) { choices.insert(current, at: 1) }
        return [
            ParamSpec("source", .choice(choices), "NDI or local loopback stream to receive from", group: "NDI"),
            ParamSpec("paused", .bool, "hold the current frame", group: "NDI"),
        ]
    }

    public var needsRender: Bool {
        guard !paused else { return false }
        return NDIRuntime.shared.isNativeLoaded
            || NDIRuntime.shared.loopbackTexture(named: sourceName) !== lastSource
            || outputTexture == nil
    }

    public init(id: NodeID, sourceName: String, context: RenderContext) {
        self.id = id
        self.sourceName = sourceName
        self.context = context
        updateBadge(foundFrame: false)
    }

    deinit {
        let bits = receiver.map { UInt(bitPattern: $0) }
        DispatchQueue.main.async {
            if let bits, let ptr = UnsafeMutableRawPointer(bitPattern: bits) {
                NDIRuntime.shared.destroyReceiver(ptr)
            }
        }
    }

    public func stop() {
        if let receiver {
            NDIRuntime.shared.destroyReceiver(receiver)
            self.receiver = nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("source", .string(let s)):
            let next = s == "auto" ? "" : s
            guard next != sourceName else { return }
            sourceName = next
            lastSource = nil
            if let receiver {
                NDIRuntime.shared.destroyReceiver(receiver)
                self.receiver = nil
            }
            updateBadge(foundFrame: false)
        case ("paused", .bool(let on)):
            paused = on
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "source": .string(sourceName.isEmpty ? "auto" : sourceName)
        case "paused": .bool(paused)
        default: nil
        }
    }

    private func updateBadge(foundFrame: Bool) {
        if foundFrame {
            statusBadge = nil
        } else if NDIRuntime.shared.isNativeLoaded {
            let label = sourceName.isEmpty ? "any source" : sourceName
            statusBadge = "waiting for NDI: \(label)"
        } else {
            statusBadge = "NDI runtime missing (ndi.video)"
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard !paused else { return }
        if let src = NDIRuntime.shared.loopbackTexture(named: sourceName) {
            lastSource = src
            updateBadge(foundFrame: true)
            if outputTexture == nil || outputTexture?.width != src.width || outputTexture?.height != src.height {
                outputTexture = try? context.makeTarget(width: src.width, height: src.height)
            }
            if let dst = outputTexture {
                context.copyTexture(src, into: dst, flipY: false, on: commandBuffer)
            }
            return
        }

        if NDIRuntime.shared.isNativeLoaded {
            if receiver == nil, let created = NDIRuntime.shared.createReceiver(matching: sourceName) {
                receiver = created.receiver
            }
            if let receiver,
               let frameTex = NDIRuntime.shared.captureFrame(receiver: receiver, into: context, existing: standbyTexture) {
                if frameTex !== outputTexture { standbyTexture = outputTexture }
                outputTexture = frameTex
                updateBadge(foundFrame: true)
                return
            }
        }
        if outputTexture == nil { updateBadge(foundFrame: false) }
    }
}

/// Publishes its wired `"in"` texture to NDI (`NDIRuntime` loopback + native NDI if installed)
/// and mirrors the frame to `outputTexture` for live preview in the workspace.
@MainActor
public final class NDIOutNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public let id: NodeID
    public let streamName: String
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var enabled = true
    private var dirty = true
    private var stopped = false
    nonisolated(unsafe) private var sender: UnsafeMutableRawPointer?
    private var staging: [UInt8] = []

    public var paramSpecs: [ParamSpec] {
        [ParamSpec("enabled", .bool, "publish frames to NDI receivers", group: "NDI")]
    }

    public var needsRender: Bool {
        dirty || inputs["in"] !== outputTexture
    }

    public init(id: NodeID, streamName: String, context: RenderContext) {
        self.id = id
        self.streamName = streamName
        self.context = context
        if !NDIRuntime.shared.isNativeLoaded {
            statusBadge = "NDI local loopback only (ndi.video)"
        }
    }

    deinit {
        let name = streamName
        let senderBits = sender.map { UInt(bitPattern: $0) }
        DispatchQueue.main.async {
            NDIRuntime.shared.unpublishLoopback(name: name)
            if let senderBits, let ptr = UnsafeMutableRawPointer(bitPattern: senderBits) {
                NDIRuntime.shared.destroySender(ptr)
            }
        }
    }

    public func stop() {
        stopped = true
        NDIRuntime.shared.unpublishLoopback(name: streamName)
        if let sender {
            NDIRuntime.shared.destroySender(sender)
            self.sender = nil
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures["in"] !== inputs["in"] else { return }
        inputs = textures
        dirty = true
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        if case ("enabled", .bool(let on)) = (name, value) {
            enabled = on
            dirty = true
            if !on { NDIRuntime.shared.unpublishLoopback(name: streamName) }
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        name == "enabled" ? .bool(enabled) : nil
    }

    private func sendLatestNativeFrame() {
        guard !stopped, enabled, let sender, let tex = outputTexture else { return }
        let w = tex.width, h = tex.height, rowBytes = w * 4
        let needed = rowBytes * h
        if staging.count != needed { staging = [UInt8](repeating: 0, count: needed) }
        tex.getBytes(&staging, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        staging.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            NDIRuntime.shared.sendFrame(sender: sender, bytes: base, width: w, height: h)
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        guard !stopped else { return }
        guard let src = inputs["in"] else {
            statusBadge = NDIRuntime.shared.isNativeLoaded ? "no input connected" : "NDI runtime missing (ndi.video)"
            return
        }
        statusBadge = NDIRuntime.shared.isNativeLoaded ? nil : "NDI local loopback only (ndi.video)"
        if outputTexture == nil || outputTexture?.width != src.width || outputTexture?.height != src.height {
            outputTexture = try? context.makeTarget(width: src.width, height: src.height)
        }
        if let dst = outputTexture {
            context.copyTexture(src, into: dst, flipY: false, on: commandBuffer)
        }
        if enabled, let published = outputTexture {
            NDIRuntime.shared.publishLoopback(name: streamName, texture: published)
            if NDIRuntime.shared.isNativeLoaded {
                if sender == nil {
                    sender = NDIRuntime.shared.createSender(name: streamName)
                }
                commandBuffer.addCompletedHandler { [weak self] _ in
                    Task { @MainActor in self?.sendLatestNativeFrame() }
                }
            }
        }
    }
}
