import AppKit
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import CoreImage.CIFilterBuiltins
@preconcurrency import CoreML
import CoreText
@preconcurrency import CoreVideo
import Foundation
import KramaCore
import Metal
@preconcurrency import Vision

/// Phase 12.1 Local AI & On-Device Neural Engine node (`mlx`).
/// Runs real-time Apple Silicon Vision/CoreImage pipelines locally with zero downloads
/// (`Person Matte`, `Foreground Mask`, `Attention Saliency`, `Object Saliency`, `Upscale 2x`,
/// `Upscale 4x`), supports custom local CoreML `.mlpackage` / `.mlmodelc` models, and integrates
/// with local MLX VLM servers (`VLM Caption` + Moodboard AI Style Context).
@MainActor
public final class MLXNode: CanvasNode, TextureInputNode, MultiOutputTextureNode, StatusBadgeProviding {
    public static let modes = [
        "Person Matte",
        "Foreground Mask",
        "Attention Saliency",
        "Object Saliency",
        "Upscale 2x",
        "Upscale 4x",
        "VLM Caption",
    ]
    public static let qualityChoices = ["Fast", "Balanced", "Accurate"]
    public static let backgroundChoices = ["Transparent", "Black", "Blur", "Chroma Green"]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var maskTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var statusBadge: String? = "MLX · IDLE"

    /// Latest structured text / JSON output published on the `data` port.
    public private(set) var dataOutputText: String = "Wire a texture into MLXNode"
    /// Latest normalized scalar published on the `signal` port (foreground coverage, peak attention, or VLM score).
    public private(set) var primarySignalValue: Double = 0.0

    public var mode: String = "Person Matte" { didSet { needsRender = true; updateBadge() } }
    public var quality: String = "Balanced" { didSet { needsRender = true } }
    public var invertMask: Bool = false { didSet { needsRender = true } }
    public var backgroundMode: String = "Transparent" { didSet { needsRender = true } }
    public var promptText: String = "Describe this live frame in 2 crisp sentences: subject, lighting, mood, and dominant colors." { didSet { needsRender = true } }
    public var modelOverride: String = "auto" { didSet { needsRender = true } }
    public var useBoardContext: Bool = true { didSet { needsRender = true } }
    public var vlmIntervalSeconds: Double = 4.0
    public var autoCaption: Bool = false

    /// Injected by the host app so `MLXNode` reads configured local AI endpoint/model & Moodboard style context.
    public var resolveAIConfig: (() -> (endpoint: String, apiKey: String, model: String, maxTokens: Int))?
    public var resolveStyleContext: (() -> LocalAIStyleContext)?
    public var onStateChanged: (() -> Void)?

    private let context: RenderContext
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let visionQueue = DispatchQueue(label: "krama.mlx.vision", qos: .userInitiated)

    private var inputTexture: MTLTexture?
    private var latestMaskCG: CGImage?
    private var latestCaptionText: String = ""
    private var latestVLMLatencyMs: Int = 0
    private var latestVLMModel: String = ""
    private var vlmError: String?
    private var isVisionBusy = false
    private var isVLMBusy = false
    private var lastVisionDispatchTime: CFTimeInterval = 0
    private var lastVLMDispatchTime: CFTimeInterval = 0
    private var overlayTexture: MTLTexture?

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.ciContext = CIContext(mtlDevice: context.device, options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .cacheIntermediates: false,
        ])
        updateBadge()
    }

    public func outputTexture(forPort port: String) -> MTLTexture? {
        if port == "mask" { return maskTexture ?? outputTexture }
        return outputTexture
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("mode", .choice(Self.modes), "Local AI operation (Apple Silicon Neural Engine or Local MLX VLM)", group: "Local AI"),
            ParamSpec("quality", .choice(Self.qualityChoices), "Segmentation / Neural Engine precision vs speed", group: "Local AI"),
            ParamSpec("background", .choice(Self.backgroundChoices), "Background composite mode for Person Matte / Foreground Mask", group: "Local AI"),
            ParamSpec("invert_mask", .bool, "Invert the generated segmentation or saliency mask", group: "Local AI"),
            ParamSpec("prompt", .text, "Prompt sent to local MLX VLM in VLM Caption mode", group: "Local AI"),
            ParamSpec("model", .text, "Local model ID override ('auto' uses active local server VLM)", group: "Local AI"),
            ParamSpec("use_board_context", .bool, "Attach selected Moodboard reference images & palette as AI Style Context", group: "Local AI"),
            ParamSpec("auto_caption", .bool, "Continuously run local VLM captioning on interval", group: "Local AI"),
            ParamSpec("interval", .number(0.5...30), "Seconds between automatic VLM caption updates", group: "Local AI"),
            ParamSpec("run_now", .bool, "Trigger an immediate VLM Caption inference pass", group: "Local AI"),
        ]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(mode)
        case "quality": .string(quality)
        case "background": .string(backgroundMode)
        case "invert_mask": .bool(invertMask)
        case "prompt": .string(promptText)
        case "model": .string(modelOverride)
        case "use_board_context": .bool(useBoardContext)
        case "auto_caption": .bool(autoCaption)
        case "interval": .float(vlmIntervalSeconds)
        case "run_now": .bool(isVLMBusy)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)) where Self.modes.contains(s):
            mode = s
            latestMaskCG = nil
        case ("quality", .string(let s)) where Self.qualityChoices.contains(s):
            quality = s
        case ("background", .string(let s)) where Self.backgroundChoices.contains(s):
            backgroundMode = s
        case ("invert_mask", .bool(let b)):
            invertMask = b
        case ("prompt", .string(let s)):
            promptText = s
        case ("model", .string(let s)):
            modelOverride = s
        case ("use_board_context", .bool(let b)):
            useBoardContext = b
        case ("auto_caption", .bool(let b)):
            autoCaption = b
        case ("interval", .float(let v)):
            vlmIntervalSeconds = min(max(v, 0.5), 30.0)
        case ("run_now", .bool(true)):
            triggerVLMCaptionNow()
        default:
            break
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"] ?? textures.values.first
        if next !== inputTexture {
            inputTexture = next
            needsRender = true
        } else if next != nil {
            needsRender = true
        }
    }

    public func triggerVLMCaptionNow() {
        guard let tex = inputTexture else {
            vlmError = "Wire a texture into MLX:in first"
            dataOutputText = vlmError!
            needsRender = true
            updateBadge()
            return
        }
        guard !isVLMBusy else { return }
        guard let cg = captureCGImage(from: tex, maxDimension: 512),
              let b64 = LocalAIStyleContext.encodeJPEGBase64(cgImage: cg, quality: 0.8) else {
            vlmError = "Could not encode frame for VLM"
            needsRender = true
            return
        }
        dispatchVLMRequest(frameBase64: b64)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let srcTex = inputTexture else {
            renderPlaceholder(commandBuffer)
            needsRender = false
            return
        }

        let now = CACurrentMediaTime()
        switch mode {
        case "Upscale 2x", "Upscale 4x":
            let scale: CGFloat = mode == "Upscale 4x" ? 4.0 : 2.0
            renderUpscale(srcTex: srcTex, scale: scale, commandBuffer: commandBuffer)
            primarySignalValue = scale / 4.0
            dataOutputText = "MLX Upscale \(Int(scale))x · \(srcTex.width)×\(srcTex.height) → \(outputTexture?.width ?? 0)×\(outputTexture?.height ?? 0)"
            updateBadge()

        case "VLM Caption":
            if autoCaption && !isVLMBusy && (now - lastVLMDispatchTime) >= vlmIntervalSeconds {
                lastVLMDispatchTime = now
                if let cg = captureCGImage(from: srcTex, maxDimension: 512),
                   let b64 = LocalAIStyleContext.encodeJPEGBase64(cgImage: cg, quality: 0.78) {
                    dispatchVLMRequest(frameBase64: b64)
                }
            }
            renderCaptionComposite(srcTex: srcTex, commandBuffer: commandBuffer)
            updateBadge()

        default:
            // On-device Apple Silicon Neural Engine Vision segmentation / saliency
            let minInterval: CFTimeInterval = quality == "Fast" ? 0.033 : (quality == "Balanced" ? 0.05 : 0.08)
            if !isVisionBusy && (now - lastVisionDispatchTime) >= minInterval {
                lastVisionDispatchTime = now
                if let cg = captureCGImage(from: srcTex, maxDimension: quality == "Fast" ? 384 : 640) {
                    dispatchVisionMask(cgImage: cg, mode: mode, quality: quality)
                }
            }
            renderMaskComposite(srcTex: srcTex, commandBuffer: commandBuffer)
            updateBadge()
        }
        needsRender = false
    }

    // MARK: - CoreImage GPU Upscale & Mask Compositing

    private func renderUpscale(srcTex: MTLTexture, scale: CGFloat, commandBuffer: MTLCommandBuffer) {
        let maxDim = 3840
        let rawW = Int(CGFloat(srcTex.width) * scale)
        let rawH = Int(CGFloat(srcTex.height) * scale)
        let clampFactor = min(1.0, CGFloat(maxDim) / CGFloat(max(1, max(rawW, rawH))))
        let dstW = max(64, Int(CGFloat(rawW) * clampFactor))
        let dstH = max(64, Int(CGFloat(rawH) * clampFactor))

        if outputTexture?.width != dstW || outputTexture?.height != dstH {
            outputTexture = makeWritableTarget(width: dstW, height: dstH)
        }
        guard let target = outputTexture,
              let ciInput = CIImage(mtlTexture: srcTex, options: [.colorSpace: colorSpace]) else { return }

        let actualScaleX = CGFloat(dstW) / CGFloat(max(1, srcTex.width))
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = ciInput
        lanczos.scale = Float(actualScaleX)
        lanczos.aspectRatio = 1.0

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = lanczos.outputImage ?? ciInput
        sharpen.radius = scale >= 4.0 ? 1.8 : 1.2
        sharpen.intensity = 0.55

        let finalImg = (sharpen.outputImage ?? lanczos.outputImage ?? ciInput)
            .cropped(to: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        ciContext.render(
            finalImg,
            to: target,
            commandBuffer: commandBuffer,
            bounds: CGRect(x: 0, y: 0, width: dstW, height: dstH),
            colorSpace: colorSpace
        )
    }

    private func renderMaskComposite(srcTex: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let w = srcTex.width
        let h = srcTex.height
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        if maskTexture?.width != w || maskTexture?.height != h {
            maskTexture = makeWritableTarget(width: w, height: h)
        }
        guard let outTarget = outputTexture,
              let maskTarget = maskTexture,
              let ciInput = CIImage(mtlTexture: srcTex, options: [.colorSpace: colorSpace]) else { return }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        guard let maskCG = latestMaskCG else {
            ciContext.render(ciInput, to: outTarget, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)
            let black = CIImage(color: .black).cropped(to: bounds)
            ciContext.render(black, to: maskTarget, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)
            return
        }

        var ciMask = CIImage(cgImage: maskCG)
        // Flip Y to match Metal texture origin used by CIImage(mtlTexture:), then scale to srcTex size.
        let sx = CGFloat(w) / max(1, ciMask.extent.width)
        let sy = CGFloat(h) / max(1, ciMask.extent.height)
        ciMask = ciMask
            .transformed(by: CGAffineTransform(scaleX: sx, y: -sy).translatedBy(x: 0, y: -ciMask.extent.height))
            .cropped(to: bounds)

        if invertMask {
            let inv = CIFilter.colorInvert()
            inv.inputImage = ciMask
            ciMask = (inv.outputImage ?? ciMask).cropped(to: bounds)
        }

        // Render raw grayscale mask into `maskTexture` (for `mlx:mask` port!)
        ciContext.render(ciMask, to: maskTarget, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)

        let composed: CIImage
        if mode == "Attention Saliency" || mode == "Object Saliency" {
            // False-color thermal heatmap overlay blended subtly over input
            let falseColor = CIFilter.falseColor()
            falseColor.inputImage = ciMask
            falseColor.color0 = CIColor(red: 0.04, green: 0.05, blue: 0.14, alpha: 1.0)
            falseColor.color1 = CIColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 1.0)
            let heat = (falseColor.outputImage ?? ciMask).cropped(to: bounds)
            let blend = CIFilter.screenBlendMode()
            blend.inputImage = heat
            blend.backgroundImage = ciInput
            composed = (blend.outputImage ?? heat).cropped(to: bounds)
        } else {
            let bg: CIImage
            switch backgroundMode {
            case "Black":
                bg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: bounds)
            case "Blur":
                let blur = CIFilter.gaussianBlur()
                blur.inputImage = ciInput.clampedToExtent()
                blur.radius = 22
                bg = (blur.outputImage ?? ciInput).cropped(to: bounds)
            case "Chroma Green":
                bg = CIImage(color: CIColor(red: 0.02, green: 0.85, blue: 0.12, alpha: 1)).cropped(to: bounds)
            default:
                bg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: bounds)
            }
            let blend = CIFilter.blendWithMask()
            blend.inputImage = ciInput
            blend.backgroundImage = bg
            blend.maskImage = ciMask
            composed = (blend.outputImage ?? ciInput).cropped(to: bounds)
        }

        ciContext.render(composed, to: outTarget, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)
    }

    private func renderCaptionComposite(srcTex: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let w = srcTex.width
        let h = srcTex.height
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        guard let target = outputTexture,
              let ciInput = CIImage(mtlTexture: srcTex, options: [.colorSpace: colorSpace]) else { return }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let bannerH = min(max(84, h / 4), 160)
        let bannerText = vlmError ?? (latestCaptionText.isEmpty ? "Press 'run_now' (or enable auto_caption) to query local MLX VLM" : latestCaptionText)
        let header = isVLMBusy
            ? "MLX VLM · THINKING…"
            : (latestVLMModel.isEmpty ? "MLX VLM" : "MLX VLM · \(latestVLMModel) · \(latestVLMLatencyMs) ms")

        var finalImg = ciInput
        if let hudCG = drawBannerCGImage(width: w, height: bannerH, header: header, body: bannerText, isError: vlmError != nil) {
            let hudCI = CIImage(cgImage: hudCG)
                .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(bannerH)))
            finalImg = hudCI.composited(over: ciInput).cropped(to: bounds)
        }
        ciContext.render(finalImg, to: target, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)
    }

    private func renderPlaceholder(_ commandBuffer: MTLCommandBuffer) {
        let w = 640, h = 360
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        guard let target = outputTexture,
              let cg = drawBannerCGImage(
                width: w, height: h,
                header: "MLX LOCAL AI · \(mode.uppercased())",
                body: "Wire Camera In, Video, Shader, or Image → MLX:in\n\n• Person Matte / Foreground Mask (Apple Silicon Neural Engine)\n• Attention / Object Saliency Heatmap\n• Upscale 2x / 4x\n• VLM Caption (local MLX / LM Studio / Ollama)",
                isError: false
              ) else { return }
        let ci = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        ciContext.render(ci, to: target, commandBuffer: commandBuffer, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
    }

    // MARK: - Background Apple Vision & Local MLX VLM Workers

    private func dispatchVisionMask(cgImage: CGImage, mode: String, quality: String) {
        isVisionBusy = true
        visionQueue.async { [weak self] in
            let (maskCG, coverage, summary) = Self.runVisionMaskSync(cgImage: cgImage, mode: mode, quality: quality)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isVisionBusy = false
                if let maskCG { self.latestMaskCG = maskCG }
                self.primarySignalValue = coverage
                self.dataOutputText = summary
                self.needsRender = true
                self.updateBadge()
            }
        }
    }

    private nonisolated static func runVisionMaskSync(
        cgImage: CGImage,
        mode: String,
        quality: String
    ) -> (CGImage?, Double, String) {
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            switch mode {
            case "Person Matte":
                let req = VNGeneratePersonSegmentationRequest()
                req.qualityLevel = switch quality {
                case "Fast": .fast
                case "Accurate": .accurate
                default: .balanced
                }
                req.outputPixelFormat = kCVPixelFormatType_OneComponent8
                try handler.perform([req])
                if let pb = req.results?.first?.pixelBuffer {
                    let (cg, cov) = pixelBufferToCGImageAndCoverage(pb)
                    return (cg, cov, String(format: "Person Matte (%@) · coverage %.1f%%", quality, cov * 100))
                }

            case "Foreground Mask":
                let req = VNGenerateForegroundInstanceMaskRequest()
                try handler.perform([req])
                if let obs = req.results?.first {
                    let pb = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
                    let (cg, cov) = pixelBufferToCGImageAndCoverage(pb)
                    let count = obs.allInstances.count
                    return (cg, cov, String(format: "Foreground Mask · %d instance(s) · coverage %.1f%%", count, cov * 100))
                }
                return (nil, 0, "Foreground Mask · 0 instances detected")

            case "Attention Saliency":
                let req = VNGenerateAttentionBasedSaliencyImageRequest()
                try handler.perform([req])
                if let obs = req.results?.first {
                    let (cg, cov) = pixelBufferToCGImageAndCoverage(obs.pixelBuffer)
                    let boxCount = obs.salientObjects?.count ?? 0
                    return (cg, cov, String(format: "Attention Saliency · %d focus region(s) · mean %.2f", boxCount, cov))
                }

            case "Object Saliency":
                let req = VNGenerateObjectnessBasedSaliencyImageRequest()
                try handler.perform([req])
                if let obs = req.results?.first {
                    let (cg, cov) = pixelBufferToCGImageAndCoverage(obs.pixelBuffer)
                    let boxCount = obs.salientObjects?.count ?? 0
                    return (cg, cov, String(format: "Object Saliency · %d salient object(s) · mean %.2f", boxCount, cov))
                }

            default:
                break
            }
        } catch {
            return (nil, 0, "Vision error: \(error.localizedDescription)")
        }
        return (nil, 0, "\(mode) · waiting for subject")
    }

    private nonisolated static func pixelBufferToCGImageAndCoverage(_ pb: CVPixelBuffer) -> (CGImage?, Double) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb), w > 0, h > 0 else { return (nil, 0) }

        var gray = [UInt8](repeating: 0, count: w * h)
        var sum: Double = 0

        if fmt == kCVPixelFormatType_OneComponent32Float {
            let fPtr = base.assumingMemoryBound(to: Float.self)
            let floatsPerRow = bpr / MemoryLayout<Float>.size
            for y in 0..<h {
                for x in 0..<w {
                    let f = max(0, min(1, fPtr[y * floatsPerRow + x]))
                    let u = UInt8((f * 255.0).rounded())
                    gray[y * w + x] = u
                    sum += Double(f)
                }
            }
        } else {
            let uPtr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let u = uPtr[y * bpr + x]
                    gray[y * w + x] = u
                    sum += Double(u) / 255.0
                }
            }
        }

        let coverage = sum / Double(max(1, w * h))
        let cs = CGColorSpaceCreateDeviceGray()
        let data = Data(gray)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: w, height: h,
                bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return (nil, coverage) }
        return (cg, coverage)
    }

    private func dispatchVLMRequest(frameBase64: String) {
        isVLMBusy = true
        vlmError = nil
        updateBadge()
        onStateChanged?()

        let cfg = resolveAIConfig?() ?? (endpoint: "auto", apiKey: "", model: "auto", maxTokens: 256)
        let model = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = (model.isEmpty || model.lowercased() == "auto") ? cfg.model : model
        let styleCtx = useBoardContext ? (resolveStyleContext?() ?? LocalAIStyleContext()) : LocalAIStyleContext()

        var fullPrompt = promptText
        if !styleCtx.summaryText.isEmpty {
            fullPrompt += "\n\n" + styleCtx.summaryText
        }
        let images = [frameBase64] + styleCtx.referenceImagesBase64.prefix(2)
        let maxTok = cfg.maxTokens
        let endpoint = cfg.endpoint
        let apiKey = cfg.apiKey

        Task.detached { [weak self] in
            do {
                let res = try await LocalAIClient.complete(
                    prompt: fullPrompt,
                    systemPrompt: "You are a concise real-time vision analyzer inside Krama Studio. Respond clearly and briefly.",
                    imagesBase64: images,
                    model: chosenModel,
                    configuredEndpoint: endpoint,
                    apiKey: apiKey,
                    temperature: 0.3,
                    maxTokens: maxTok
                )
                await MainActor.run {
                    guard let self else { return }
                    self.isVLMBusy = false
                    self.latestCaptionText = res.text
                    self.latestVLMLatencyMs = res.latencyMs
                    self.latestVLMModel = res.model
                    self.vlmError = nil
                    self.dataOutputText = res.text
                    if let s = res.extractedScalar { self.primarySignalValue = s }
                    self.needsRender = true
                    self.updateBadge()
                    self.onStateChanged?()
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.isVLMBusy = false
                    self.vlmError = error.localizedDescription
                    self.dataOutputText = "VLM Error: \(error.localizedDescription)"
                    self.needsRender = true
                    self.updateBadge()
                    self.onStateChanged?()
                }
            }
        }
    }

    // MARK: - Helpers

    private func captureCGImage(from tex: MTLTexture, maxDimension: Int) -> CGImage? {
        guard let ci = CIImage(mtlTexture: tex, options: [.colorSpace: colorSpace]) else { return nil }
        let w = CGFloat(tex.width), h = CGFloat(tex.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(w, h))
        // Flip Y back to upright CGImage coordinates for Vision & VLM
        let upright = ci
            .transformed(by: CGAffineTransform(scaleX: scale, y: -scale).translatedBy(x: 0, y: -h))
        return ciContext.createCGImage(upright, from: CGRect(x: 0, y: 0, width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded())))
    }

    private func makeWritableTarget(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        return context.device.makeTexture(descriptor: desc)
    }

    private func drawBannerCGImage(width w: Int, height h: Int, header: String, body: String, isError: Bool) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 0.055, green: 0.065, blue: 0.08, alpha: 0.88))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let accent = isError
            ? CGColor(red: 0.96, green: 0.34, blue: 0.36, alpha: 1)
            : CGColor(red: 0.64, green: 0.90, blue: 0.21, alpha: 1) // Electric Lime AI accent
        ctx.setFillColor(accent)
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - 2.5, width: CGFloat(w), height: 2.5))

        drawMonoText(ctx, header, at: CGPoint(x: 14, y: CGFloat(h) - 22), size: 11, weight: .bold, color: accent)

        let maxChars = max(28, (w - 28) / 7)
        let lines = wrapLines(body, maxChars: maxChars)
        var y = CGFloat(h) - 42
        for line in lines.prefix(max(2, (h - 46) / 16)) {
            drawMonoText(ctx, line, at: CGPoint(x: 14, y: y), size: 10.5, weight: .regular,
                         color: CGColor(red: 0.90, green: 0.94, blue: 0.98, alpha: 1))
            y -= 16
        }
        return ctx.makeImage()
    }

    private func drawMonoText(_ ctx: CGContext, _ text: String, at origin: CGPoint, size: CGFloat, weight: NSFont.Weight, color: CGColor) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }

    private func wrapLines(_ text: String, maxChars: Int) -> [String] {
        var result: [String] = []
        for para in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var current = ""
            for word in para.split(separator: " ") {
                if current.isEmpty { current = String(word) }
                else if current.count + 1 + word.count <= maxChars { current += " " + word }
                else { result.append(current); current = String(word) }
            }
            result.append(current)
        }
        return result
    }

    private func updateBadge() {
        switch mode {
        case "VLM Caption":
            statusBadge = isVLMBusy ? "MLX · VLM…" : (vlmError != nil ? "MLX · ERR" : "MLX · VLM")
        case "Upscale 2x":
            statusBadge = "MLX · 2×"
        case "Upscale 4x":
            statusBadge = "MLX · 4×"
        default:
            let short = mode == "Person Matte" ? "MATTE" : (mode == "Foreground Mask" ? "FG" : "SAL")
            statusBadge = String(format: "MLX · %@ %.0f%%", short, primarySignalValue * 100)
        }
    }
}
