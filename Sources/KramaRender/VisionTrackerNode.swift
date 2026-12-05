import AppKit
import CoreVideo
import Foundation
import KramaCore
import Metal
import Vision

/// macOS `Vision` optical-flow point tracker (`KRAMA_SPEC.md` Phase 7.3).
/// Accepts an upstream `in` texture, estimates flow velocity around the tracked normalized
/// point `(x, y)` using `VNGenerateOpticalFlowRequest`, draws a crosshair + motion vector HUD
/// into `outputTexture`, and exposes normalized bus signals (`x`, `y`, `vx`, `vy`, `mag`).
@MainActor
public final class VisionTrackerNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var statusBadge: String?

    public private(set) var trackedX: Double = 0.5
    public private(set) var trackedY: Double = 0.5
    public private(set) var velocityX: Double = 0.5
    public private(set) var velocityY: Double = 0.5
    public private(set) var magnitude: Double = 0

    public var seedX: Double = 0.5 { didSet { trackedX = clamp01(seedX); needsRender = true } }
    public var seedY: Double = 0.5 { didSet { trackedY = clamp01(seedY); needsRender = true } }
    public var smoothing: Double = 0.25 { didSet { needsRender = true } }
    public var sensitivity: Double = 1.0 { didSet { needsRender = true } }
    public var showOverlay: Bool = true { didSet { needsRender = true } }
    public var resetTrigger: Bool = false {
        didSet {
            if resetTrigger {
                trackedX = clamp01(seedX)
                trackedY = clamp01(seedY)
                velocityX = 0.5
                velocityY = 0.5
                magnitude = 0
                resetTrigger = false
                needsRender = true
            }
        }
    }

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private let sampleWidth = 96
    private let sampleHeight = 54
    private var sampleTargets: [MTLTexture] = []
    private var sampleSlot = 0
    private var sampleBytes: [UInt8]
    private var crosshairTex: MTLTexture?
    private var lastAnalyzeTime: CFTimeInterval = 0
    private var isAnalyzing = false
    private var prevBuffer: CVPixelBuffer?

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.sampleBytes = [UInt8](repeating: 0, count: 96 * 54 * 4)
        if let t0 = try? context.makeTarget(width: sampleWidth, height: sampleHeight),
           let t1 = try? context.makeTarget(width: sampleWidth, height: sampleHeight) {
            self.sampleTargets = [t0, t1]
        }
        if let px = try? context.makeTarget(width: 1, height: 1) {
            var green: [UInt8] = [57, 255, 20, 255]  // BGRA neon green
            px.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &green, bytesPerRow: 4)
            self.crosshairTex = px
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("seed_x", .number(0...1), "initial normalized X point", group: "Vision"),
            ParamSpec("seed_y", .number(0...1), "initial normalized Y point", group: "Vision"),
            ParamSpec("smoothing", .number(0...0.95), "velocity smoothing", group: "Vision"),
            ParamSpec("sensitivity", .number(0.1...5), "flow gain multiplier", group: "Vision"),
            ParamSpec("overlay", .bool, "draw crosshair and motion vector", group: "Vision"),
            ParamSpec("reset", .bool, "re-center tracked point on seed", group: "Vision"),
        ]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "seed_x": .float(seedX)
        case "seed_y": .float(seedY)
        case "smoothing": .float(smoothing)
        case "sensitivity": .float(sensitivity)
        case "overlay": .bool(showOverlay)
        case "reset": .bool(resetTrigger)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("seed_x", .float(let v)): seedX = clamp01(v)
        case ("seed_y", .float(let v)): seedY = clamp01(v)
        case ("smoothing", .float(let v)): smoothing = min(max(v, 0), 0.95)
        case ("sensitivity", .float(let v)): sensitivity = min(max(v, 0.1), 5)
        case ("overlay", .bool(let b)): showOverlay = b
        case ("reset", .bool(let b)): resetTrigger = b
        default: break
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"] ?? textures.values.first
        if next !== inputTexture {
            inputTexture = next
            needsRender = true
        } else if next != nil {
            // Upstream live textures mutate contents while reusing the same MTLTexture object.
            needsRender = true
        }
    }

    public func signalValues() -> [String: Double] {
        [
            "x": trackedX,
            "y": trackedY,
            "vx": velocityX,
            "vy": velocityY,
            "mag": magnitude,
        ]
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender else { return }
        needsRender = false

        let w = max(64, inputTexture?.width ?? 640)
        let h = max(64, inputTexture?.height ?? 360)
        if outputTexture == nil || outputTexture!.width != w || outputTexture!.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        guard let target = outputTexture else { return }

        if let src = inputTexture {
            statusBadge = nil
            context.copyTexture(src, into: target, on: commandBuffer)
            let now = CACurrentMediaTime()
            if !isAnalyzing && (now - lastAnalyzeTime) >= (1.0 / 30.0), !sampleTargets.isEmpty {
                lastAnalyzeTime = now
                let idx = sampleSlot % sampleTargets.count
                sampleSlot += 1
                let downsampled = sampleTargets[idx]
                // GPU downsample 1920x1080 -> 96x54 (~20 KB) so the CPU never reads back megabytes.
                context.drawTexture(src, rect: CGRect(x: 0, y: 0, width: 1, height: 1), into: downsampled, load: false, on: commandBuffer)
                let texWrap = SendableTexture(downsampled)
                commandBuffer.addCompletedHandler { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.analyzeDownsampledTexture(texWrap.texture)
                    }
                }
            }
        } else {
            statusBadge = "wire an input texture"
        }

        if showOverlay, let marker = crosshairTex {
            let tw = max(1, Double(target.width)), th = max(1, Double(target.height))
            let armW = 28.0 / tw, armH = 28.0 / th
            let thickX = 2.0 / tw, thickY = 2.0 / th
            let cx = trackedX, cy = trackedY
            context.drawTexture(marker, rect: CGRect(x: cx - armW * 0.5, y: cy - thickY * 0.5, width: armW, height: thickY),
                                into: target, load: true, on: commandBuffer)
            context.drawTexture(marker, rect: CGRect(x: cx - thickX * 0.5, y: cy - armH * 0.5, width: thickX, height: armH),
                                into: target, load: true, on: commandBuffer)
        }
    }

    /// Runs `VNGenerateOpticalFlowRequest` on the tiny completed `96×54` GPU-downsampled texture.
    private func analyzeDownsampledTexture(_ texture: MTLTexture) {
        guard !isAnalyzing, let currentBuffer = makePixelBuffer(fromSmallTexture: texture) else { return }
        let previous = prevBuffer
        prevBuffer = currentBuffer
        guard let previous else { return }

        isAnalyzing = true
        let cx = trackedX
        let cy = trackedY
        let gain = sensitivity
        let alpha = 1.0 - min(max(smoothing, 0), 0.95)

        let previousWrap = SendableBuffer(previous)
        let currentWrap = SendableBuffer(currentBuffer)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var dx = 0.0
            var dy = 0.0
            let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: previousWrap.buffer, options: [:])
            request.computationAccuracy = .low
            let handler = VNImageRequestHandler(cvPixelBuffer: currentWrap.buffer, options: [:])
            do {
                try handler.perform([request])
                if let obs = request.results?.first as? VNPixelBufferObservation {
                    let flow = obs.pixelBuffer
                    CVPixelBufferLockBaseAddress(flow, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(flow, .readOnly) }
                    let fw = CVPixelBufferGetWidth(flow)
                    let fh = CVPixelBufferGetHeight(flow)
                    let bpr = CVPixelBufferGetBytesPerRow(flow)
                    if let base = CVPixelBufferGetBaseAddress(flow), fw > 0, fh > 0 {
                        let px = min(max(Int(cx * Double(fw - 1)), 0), fw - 1)
                        let py = min(max(Int(cy * Double(fh - 1)), 0), fh - 1)
                        var sumX = 0.0, sumY = 0.0, count = 0.0
                        for oy in -2...2 {
                            let y = min(max(py + oy, 0), fh - 1)
                            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: SIMD2<Float>.self)
                            for ox in -2...2 {
                                let x = min(max(px + ox, 0), fw - 1)
                                let v = row[x]
                                if v.x.isFinite && v.y.isFinite {
                                    sumX += Double(v.x)
                                    sumY += Double(v.y)
                                    count += 1
                                }
                            }
                        }
                        if count > 0 {
                            dx = (sumX / count) / Double(fw) * gain
                            dy = (sumY / count) / Double(fh) * gain
                        }
                    }
                }
            } catch {
                // Keep previous tracked coordinates gracefully if Vision cannot run on synthetic frame.
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAnalyzing = false
                self.trackedX = self.clamp01(self.trackedX + dx * alpha)
                self.trackedY = self.clamp01(self.trackedY + dy * alpha)
                self.velocityX = self.clamp01(0.5 + dx * 4.0)
                self.velocityY = self.clamp01(0.5 + dy * 4.0)
                self.magnitude = self.clamp01(hypot(dx, dy) * 8.0)
                self.needsRender = true
            }
        }
    }

    private func makePixelBuffer(fromSmallTexture texture: MTLTexture) -> CVPixelBuffer? {
        let w = texture.width, h = texture.height
        guard w == sampleWidth, h == sampleHeight, texture.storageMode == .shared else { return nil }
        let bpr = w * 4
        if sampleBytes.count != bpr * h { sampleBytes = [UInt8](repeating: 0, count: bpr * h) }
        texture.getBytes(&sampleBytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess,
              let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let dstBPR = CVPixelBufferGetBytesPerRow(buffer)
        sampleBytes.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<h {
                memcpy(dstBase.advanced(by: y * dstBPR), srcBase.advanced(by: y * bpr), bpr)
            }
        }
        return buffer
    }

    private func clamp01(_ v: Double) -> Double { min(max(v, 0), 1) }
}

private struct SendableBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

private struct SendableTexture: @unchecked Sendable {
    let texture: MTLTexture
    init(_ texture: MTLTexture) { self.texture = texture }
}
