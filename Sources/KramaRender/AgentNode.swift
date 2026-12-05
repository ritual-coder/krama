import AppKit
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import CoreText
import Foundation
import KramaCore
import Metal

/// Phase 12.1 & 12.2 Triggered Local AI Agent node (`agent`).
/// Fires a local MLX / LM Studio / Ollama completion whenever its wired `trigger` signal
/// crosses `threshold` (with cooldown) or via Inspector `run_now` / `krm ai run <node>`.
/// Automatically attaches the wired `in` texture, wired `data` text, selected Role Profile,
/// and Moodboard **AI Style Context** (reference images + palette + notes), outputs structured
/// text on `data` and extracted 0..1 float on `signal`, and can pin notes back to the Moodboard.
@MainActor
public final class AgentNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public static let roleNames: [String] = LocalAIRoleProfile.builtIn.map(\.name)

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var statusBadge: String? = "AI · IDLE"

    /// Latest response text published on `agent:data`.
    public private(set) var dataOutputText: String = ""
    /// Latest extracted 0..1 numeric value published on `agent:signal`.
    public private(set) var primarySignalValue: Double = 0.0
    public private(set) var isRunning: Bool = false
    public private(set) var lastLatencyMs: Int = 0
    public private(set) var lastModelUsed: String = ""
    public private(set) var lastError: String?
    public private(set) var runCount: Int = 0
    public private(set) var lastAppliedLog: [String] = []

    /// Crisp Patchbay card readout lines.
    public var cardHeader: String {
        if isRunning { return "AI · RUNNING…" }
        if lastError != nil { return "AI · ERR" }
        return "AI · STUDIO" + (lastLatencyMs > 0 ? " · \(lastLatencyMs)ms" : "")
    }
    public var cardLines: [String] {
        if let err = lastError {
            return ["ERR: \(String(err.prefix(30)))", "Check Settings › Agents", "or start oMLX / LM Studio"]
        }
        if isRunning {
            return [
                "Model running…",
                applyActions ? "Live Studio Actions: ON" : "Read-only mode",
                String(promptText.prefix(30)),
            ]
        }
        if dataOutputText.isEmpty && lastAppliedLog.isEmpty {
            return [
                applyActions ? "actions: LIVE STUDIO ON" : "actions: text-only",
                useBoardContext ? "Moodboard context: ON" : "Moodboard context: OFF",
                "Click Run Now or wire trigger",
            ]
        }
        var lines: [String] = []
        if !lastAppliedLog.isEmpty {
            lines.append("ACT(\(lastAppliedLog.count)): \(String(lastAppliedLog[0].prefix(24)))")
        }
        let clean = dataOutputText.replacingOccurrences(of: "\n", with: " ")
        if !clean.isEmpty {
            lines.append(String(clean.prefix(32)))
            if lines.count < 3 && clean.count > 32 {
                lines.append(String(clean.dropFirst(32).prefix(32)))
            }
        }
        lines.append(String(format: "sig %.3f · runs #%d · %@", primarySignalValue, runCount, lastModelUsed.isEmpty ? "local" : String(lastModelUsed.prefix(16))))
        return lines
    }

    // Inspector parameters
    public var roleName: String = "Local AI" { didSet { needsRender = true; updateBadge() } }
    public var promptText: String = "Build or modify something in Krama Studio (nodes, wires, shaders, 3D, signals, or palettes)." { didSet { needsRender = true } }
    public var modelOverride: String = "auto" { didSet { needsRender = true } }
    public var threshold: Double = 0.5 { didSet { needsRender = true } }
    public var cooldownSeconds: Double = 5.0
    public var applyActions: Bool = true { didSet { needsRender = true } }
    public var useBoardContext: Bool = true { didSet { needsRender = true } }
    public var boardGroupFilter: String = "" { didSet { needsRender = true } }
    public var postToBoard: Bool = false

    // Host hooks
    public struct StudioContext: Sendable {
        public var summary: String
        public var commandCatalog: String
        public var wiredTargetName: String?
        public var wiredTargetSummary: String?
        public var wiredShaderName: String?
        public var wiredShaderPath: String?
        public var wiredShaderSource: String?
        public var wiredShaderError: String?

        public init(
            summary: String = "",
            commandCatalog: String = "",
            wiredTargetName: String? = nil,
            wiredTargetSummary: String? = nil,
            wiredShaderName: String? = nil,
            wiredShaderPath: String? = nil,
            wiredShaderSource: String? = nil,
            wiredShaderError: String? = nil
        ) {
            self.summary = summary
            self.commandCatalog = commandCatalog
            self.wiredTargetName = wiredTargetName
            self.wiredTargetSummary = wiredTargetSummary
            self.wiredShaderName = wiredShaderName
            self.wiredShaderPath = wiredShaderPath
            self.wiredShaderSource = wiredShaderSource
            self.wiredShaderError = wiredShaderError
        }
    }

    public struct ActionExecutionReport: Sendable {
        public var logLines: [String]
        public var shaderCompileError: String?
        public var failedShaderSource: String?
        public var modifiedShaderPath: String?

        public init(logLines: [String] = [], shaderCompileError: String? = nil, failedShaderSource: String? = nil, modifiedShaderPath: String? = nil) {
            self.logLines = logLines
            self.shaderCompileError = shaderCompileError
            self.failedShaderSource = failedShaderSource
            self.modifiedShaderPath = modifiedShaderPath
        }
    }

    public var resolveAIConfig: (() -> (endpoint: String, apiKey: String, model: String, maxTokens: Int))?
    public var resolveStyleContext: ((String) -> LocalAIStyleContext)?
    public var resolveStudioContext: (() -> StudioContext)?
    public var onExecuteActions: (([LocalAIStudioAction], _ preferredShaderPath: String?) async -> ActionExecutionReport)?
    public var onPostBoardNote: ((String, String) -> Void)?
    public var onStateChanged: (() -> Void)?

    private let context: RenderContext
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var inputTexture: MTLTexture?
    private var wiredDataText: String = ""
    private var prevTriggerValue: Double = 0.0
    private var lastTriggerFireTime: CFTimeInterval = -1e9
    private var lastStyleSummaryCount: Int = 0
    private var lastWiredTargetName: String?
    private var pixels = (width: 680, height: 420)

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.ciContext = CIContext(mtlDevice: context.device, options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .cacheIntermediates: false,
        ])
        updateBadge()
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("prompt", .text, "Prompt sent to the local AI model when triggered", group: "Local AI"),
            ParamSpec("run_now", .bool, "Run this local AI agent now (shows live Running state while generating)", group: "Local AI"),
            ParamSpec("apply_actions", .bool, "Act directly on Krama Studio (run safe krm commands, create/live-edit shaders, build palettes)", group: "Local AI"),
            ParamSpec("apply_last", .bool, "Re-apply parsed Krama commands/shaders from the last response", group: "Local AI"),
            ParamSpec("model", .text, "Local model ID override ('auto' selects loaded local server model)", group: "Local AI"),
            ParamSpec("threshold", .number(0.05...0.99), "Rising-edge trigger threshold on the `trigger` signal socket", group: "Local AI"),
            ParamSpec("cooldown", .number(0.5...60), "Minimum seconds between automatic trigger runs", group: "Local AI"),
            ParamSpec("use_board_context", .bool, "Attach Moodboard reference images, palette & notes as AI Style Context", group: "Local AI"),
            ParamSpec("board_group", .text, "Optional Moodboard group name to pull AI Style Context from (empty = selected/all)", group: "Local AI"),
            ParamSpec("post_to_board", .bool, "Automatically pin each agent response onto the Moodboard blackboard", group: "Local AI"),
        ]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "prompt": .string(promptText)
        case "apply_actions": .bool(applyActions)
        case "model": .string(modelOverride)
        case "threshold": .float(threshold)
        case "cooldown": .float(cooldownSeconds)
        case "use_board_context": .bool(useBoardContext)
        case "board_group": .string(boardGroupFilter)
        case "post_to_board": .bool(postToBoard)
        case "run_now": .bool(isRunning)
        case "apply_last": .bool(false)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("prompt", .string(let s)): promptText = s
        case ("apply_actions", .bool(let b)): applyActions = b
        case ("model", .string(let s)): modelOverride = s
        case ("threshold", .float(let v)): threshold = min(max(v, 0.05), 0.99)
        case ("cooldown", .float(let v)): cooldownSeconds = min(max(v, 0.5), 60.0)
        case ("use_board_context", .bool(let b)): useBoardContext = b
        case ("board_group", .string(let s)): boardGroupFilter = s
        case ("post_to_board", .bool(let b)): postToBoard = b
        case ("run_now", .bool(true)): runNow()
        case ("apply_last", .bool(true)): applyLastResponseActions()
        default: break
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        inputTexture = textures["in"] ?? textures.values.first
    }

    /// Feeds the wired `trigger` signal and optional wired `data` text each frame.
    /// Fires automatically on rising-edge crossing of `threshold` respecting `cooldownSeconds`.
    public func evaluateTrigger(signalValue: Double?, wiredData: String?, now: CFTimeInterval = CACurrentMediaTime()) {
        if let wiredData {
            wiredDataText = wiredData
        } else {
            wiredDataText = ""
        }
        guard let val = signalValue, val.isFinite else {
            prevTriggerValue = 0
            return
        }
        let crossedUp = prevTriggerValue < threshold && val >= threshold
        prevTriggerValue = val
        if crossedUp && !isRunning && (now - lastTriggerFireTime) >= cooldownSeconds {
            lastTriggerFireTime = now
            runNow()
        }
    }

    /// Re-parses and executes Studio Actions from the last AI response on demand.
    public func applyLastResponseActions() {
        let actions = LocalAIActionParser.parseActions(from: dataOutputText)
        guard !actions.isEmpty, let exec = onExecuteActions else { return }
        let shaderPath = resolveStudioContext?().wiredShaderPath
        Task { @MainActor [weak self] in
            guard let self else { return }
            let report = await exec(actions, shaderPath)
            self.lastAppliedLog = report.logLines
            self.needsRender = true
            self.updateBadge()
            self.onStateChanged?()
        }
    }

    /// Manually or programmatically triggers one local AI inference pass.
    public func runNow(overridePrompt: String? = nil) {
        guard !isRunning else { return }
        isRunning = true
        lastError = nil
        lastAppliedLog = []
        needsRender = true
        updateBadge()
        onStateChanged?()

        let cfg = resolveAIConfig?() ?? (endpoint: "auto", apiKey: "", model: "auto", maxTokens: 1024)
        let mOverride = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = (mOverride.isEmpty || mOverride.lowercased() == "auto") ? cfg.model : mOverride
        let styleCtx = useBoardContext ? (resolveStyleContext?(boardGroupFilter) ?? LocalAIStyleContext()) : LocalAIStyleContext()
        let studioCtx = applyActions ? (resolveStudioContext?() ?? StudioContext()) : StudioContext()
        lastStyleSummaryCount = styleCtx.itemCount
        lastWiredTargetName = studioCtx.wiredTargetName

        var images: [String] = []
        if let tex = inputTexture, let cg = captureCGImage(from: tex, maxDimension: 512),
           let b64 = LocalAIStyleContext.encodeJPEGBase64(cgImage: cg, quality: 0.78) {
            images.append(b64)
        }
        images.append(contentsOf: styleCtx.referenceImagesBase64.prefix(2))

        var composedPrompt = (overridePrompt?.isEmpty == false ? overridePrompt! : promptText)
        if !wiredDataText.isEmpty {
            composedPrompt += "\n\nWired Input Data:\n\(wiredDataText.prefix(1200))"
        }
        if !styleCtx.summaryText.isEmpty {
            composedPrompt += "\n\n\(styleCtx.summaryText)"
        }

        let endpoint = cfg.endpoint
        let apiKey = cfg.apiKey
        let maxTokens = applyActions ? max(cfg.maxTokens, 1280) : cfg.maxTokens
        let baseSys = LocalAIActionParser.unifiedStudioSystemPrompt
        let sysPrompt = applyActions
            ? baseSys + LocalAIActionParser.studioActionSystemAppendix(
                studioSummary: studioCtx.summary,
                commandCatalog: studioCtx.commandCatalog,
                wiredTargetSummary: studioCtx.wiredTargetSummary,
                wiredShaderName: studioCtx.wiredShaderName,
                wiredShaderSource: studioCtx.wiredShaderSource,
                wiredShaderError: studioCtx.wiredShaderError
            )
            : baseSys
        let temp = 0.3
        let shouldApply = applyActions
        let shouldPostBoard = postToBoard
        let currentRoleName = "Local AI"
        let preferredShaderPath = studioCtx.wiredShaderPath

        Task.detached { [weak self] in
            do {
                let res = try await LocalAIClient.complete(
                    prompt: composedPrompt,
                    systemPrompt: sysPrompt,
                    imagesBase64: images,
                    model: chosenModel,
                    configuredEndpoint: endpoint,
                    apiKey: apiKey,
                    temperature: temp,
                    maxTokens: maxTokens
                )
                await MainActor.run {
                    guard let self else { return }
                    self.runCount += 1
                    self.lastLatencyMs = res.latencyMs
                    self.lastModelUsed = res.model
                    if res.text.isEmpty {
                        self.isRunning = false
                        self.lastError = "Model '\(res.model)' returned empty content (try raising Max Tokens in Settings › Agents or switching to a non-thinking instruct model)."
                        self.needsRender = true
                        self.updateBadge()
                        self.onStateChanged?()
                        return
                    }
                    self.dataOutputText = res.text
                    self.lastError = nil
                    if let s = res.extractedScalar { self.primarySignalValue = s }

                    let parsedActions = shouldApply ? LocalAIActionParser.parseActions(from: res.text) : []
                    if shouldApply, !parsedActions.isEmpty, let exec = self.onExecuteActions {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            var report = await exec(parsedActions, preferredShaderPath)
                            // Automatic 1-shot shader compile self-repair loop (never leaves broken code on disk!)
                            if let compileErr = report.shaderCompileError,
                               !compileErr.isEmpty {
                                let brokenSource = report.failedShaderSource
                                    ?? report.modifiedShaderPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
                                    ?? ""
                                let repairPrompt = """
                                The shader you generated failed to compile in Krama with this exact error:
                                \(compileErr)

                                Broken shader code:
                                ```
                                \(brokenSource)
                                ```

                                Fix the error strictly:
                                - NEVER declare helper functions nested inside main() or mainImage() (place helpers at top level before main/mainImage).
                                - If editing a Krama .glsl file (`/* krama ... */` + `mainImage`), KEEP the `/* krama */` header and `mainImage(out vec4 fragColor, in vec2 fragCoord)` format.
                                - If writing ISF (.fs), use UPPERCASE keys (`NAME`, `TYPE`, `DEFAULT`, `MIN`, `MAX`), valid types (`float`, `bool`, `color`, `image`), 4-float array `[r,g,b,a]` for `color` DEFAULT (never `"#hex"`), never re-declare uniforms already in INPUTS, and never name an input `in`/`out`.
                                Return ONLY the complete fixed shader in a single ```glsl / ```isf / ```metal block.
                                """
                                if let fixRes = try? await LocalAIClient.complete(
                                    prompt: repairPrompt,
                                    systemPrompt: sysPrompt,
                                    imagesBase64: [],
                                    model: res.model,
                                    configuredEndpoint: endpoint,
                                    apiKey: apiKey,
                                    temperature: 0.15,
                                    maxTokens: max(maxTokens, 1536)
                                ) {
                                    let fixActions = LocalAIActionParser.parseActions(from: fixRes.text)
                                    if !fixActions.isEmpty {
                                        let fixReport = await exec(fixActions, preferredShaderPath)
                                        report.logLines.append("Auto-repair: " + (fixReport.shaderCompileError == nil ? "compiled OK" : "still failing (original file untouched): \(fixReport.shaderCompileError ?? "")"))
                                        report.logLines.append(contentsOf: fixReport.logLines)
                                    }
                                }
                            }
                            self.isRunning = false
                            self.lastAppliedLog = report.logLines
                            if shouldPostBoard {
                                let header = report.logLines.isEmpty ? "" : "APPLIED TO STUDIO:\n" + report.logLines.map { "• \($0)" }.joined(separator: "\n") + "\n\n"
                                self.onPostBoardNote?("\(currentRoleName) #\(self.runCount)", header + res.text)
                            }
                            self.needsRender = true
                            self.updateBadge()
                            self.onStateChanged?()
                        }
                    } else {
                        self.isRunning = false
                        if shouldPostBoard {
                            self.onPostBoardNote?("\(currentRoleName) #\(self.runCount)", res.text)
                        }
                        self.needsRender = true
                        self.updateBadge()
                        self.onStateChanged?()
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.isRunning = false
                    self.lastError = error.localizedDescription
                    self.needsRender = true
                    self.updateBadge()
                    self.onStateChanged?()
                }
            }
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender || outputTexture == nil else { return }
        needsRender = false

        let w = pixels.width
        let h = pixels.height
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        guard let target = outputTexture, let cg = drawConsoleImage(width: w, height: h) else { return }
        let ci = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        ciContext.render(ci, to: target, commandBuffer: commandBuffer, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
    }

    // MARK: - Console Render

    private func drawConsoleImage(width w: Int, height h: Int) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info) else {
            return nil
        }

        // Chassis
        ctx.setFillColor(CGColor(red: 0.058, green: 0.064, blue: 0.078, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let lime = CGColor(red: 0.64, green: 0.90, blue: 0.21, alpha: 1)
        let warn = CGColor(red: 0.98, green: 0.66, blue: 0.24, alpha: 1)
        let errCol = CGColor(red: 0.96, green: 0.34, blue: 0.36, alpha: 1)
        let activeAccent = lastError != nil ? errCol : (isRunning ? warn : lime)

        // Header bar
        let barH: CGFloat = 38
        ctx.setFillColor(CGColor(red: 0.092, green: 0.104, blue: 0.128, alpha: 1))
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - barH, width: CGFloat(w), height: barH))
        ctx.setFillColor(activeAccent)
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - barH, width: 4, height: barH))

        let badge = isRunning ? "THINKING" : (lastError != nil ? "ERROR" : "AGENT")
        drawMonoText(ctx, badge, at: CGPoint(x: 14, y: CGFloat(h) - 24), size: 10.5, weight: .bold, color: activeAccent)
        drawMonoText(ctx, roleName, at: CGPoint(x: 92, y: CGFloat(h) - 24), size: 12, weight: .semibold,
                     color: CGColor(red: 0.94, green: 0.96, blue: 0.99, alpha: 1))

        let meta = lastLatencyMs > 0
            ? "\(lastModelUsed.isEmpty ? "local" : lastModelUsed) · \(lastLatencyMs)ms · #\(runCount)"
            : "trigger ≥ \(String(format: "%.2f", threshold)) · cool \(String(format: "%.0fs", cooldownSeconds))"
        drawMonoText(ctx, String(meta.prefix(40)), at: CGPoint(x: max(250, CGFloat(w) - 290), y: CGFloat(h) - 24),
                     size: 10, weight: .regular, color: CGColor(red: 0.58, green: 0.66, blue: 0.78, alpha: 1))

        let pad: CGFloat = 14
        // Context chips strip
        let chipY = CGFloat(h) - barH - 24
        let targetLabel = lastWiredTargetName.map { "TARGET: \($0)" } ?? (inputTexture != nil ? "FRAME: WIRED" : "TARGET: STUDIO")
        let chips = [
            applyActions ? "STUDIO: LIVE" : "STUDIO: READ-ONLY",
            targetLabel,
            lastAppliedLog.isEmpty ? (useBoardContext ? "BOARD: ON" : "BOARD: OFF") : "APPLIED: \(lastAppliedLog.count)",
            String(format: "SIG: %.3f", primarySignalValue),
        ].joined(separator: "   │   ")
        drawMonoText(ctx, chips, at: CGPoint(x: pad, y: chipY), size: 9.5, weight: .semibold,
                     color: CGColor(red: 0.72, green: 0.84, blue: 0.62, alpha: 1))

        // Prompt preview box
        let promptBox = CGRect(x: pad, y: chipY - 54, width: CGFloat(w) - pad * 2, height: 46)
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.112, alpha: 1))
        ctx.fill(promptBox)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.27, alpha: 1))
        ctx.stroke(promptBox)
        drawMonoText(ctx, "PROMPT", at: CGPoint(x: promptBox.minX + 8, y: promptBox.maxY - 14), size: 8.5, weight: .bold,
                     color: CGColor(red: 0.54, green: 0.62, blue: 0.74, alpha: 1))
        let pLines = wrapLines(promptText, maxChars: max(40, Int(promptBox.width / 6.6)))
        for (i, l) in pLines.prefix(2).enumerated() {
            drawMonoText(ctx, l, at: CGPoint(x: promptBox.minX + 8, y: promptBox.maxY - 28 - CGFloat(i) * 13),
                         size: 9.5, weight: .regular, color: CGColor(red: 0.80, green: 0.86, blue: 0.94, alpha: 1))
        }

        // Response body box
        let respRect = CGRect(x: pad, y: pad, width: CGFloat(w) - pad * 2, height: max(80, promptBox.minY - 10 - pad))
        ctx.setFillColor(CGColor(red: 0.044, green: 0.050, blue: 0.064, alpha: 1))
        ctx.fill(respRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.27, alpha: 1))
        ctx.stroke(respRect)

        let bodyText: String
        let bodyColor: CGColor
        if let err = lastError {
            bodyText = "Local AI Error:\n\(err)\n\nTip: Start LM Studio (:1234), mlx_lm / mlx_vlm server (:8080), or Ollama (:11434), or configure Settings › Agents › Local AI."
            bodyColor = CGColor(red: 0.98, green: 0.58, blue: 0.58, alpha: 1)
        } else if isRunning {
            bodyText = "Running local inference via \(modelOverride == "auto" ? "active local model" : modelOverride)…\nAttached: \(inputTexture != nil ? "live texture" : "text only")\(useBoardContext ? " + Moodboard AI Style Context" : "")."
            bodyColor = warn
        } else if dataOutputText.isEmpty {
            bodyText = "Ready. Wire a trigger signal (Audio beat, LFO, Vision pinch) into `trigger`, or click `run_now` in the Inspector (or run `krm ai run`).\n\nOutput text flows out of `data` (inspect with Monitor) and any 0..1 number flows out of `signal`."
            bodyColor = CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1)
        } else {
            if !lastAppliedLog.isEmpty {
                bodyText = "APPLIED TO STUDIO (\(lastAppliedLog.count)):\n"
                    + lastAppliedLog.prefix(6).map { "✓ \($0)" }.joined(separator: "\n")
                    + "\n\n" + dataOutputText
            } else {
                bodyText = dataOutputText
            }
            bodyColor = CGColor(red: 0.90, green: 0.94, blue: 0.98, alpha: 1)
        }

        let rLines = wrapLines(bodyText, maxChars: max(42, Int((respRect.width - 16) / 6.7)))
        var y = respRect.maxY - 20
        for line in rLines {
            if y < respRect.minY + 10 { break }
            drawMonoText(ctx, line, at: CGPoint(x: respRect.minX + 10, y: y), size: 10.5, weight: .regular, color: bodyColor)
            y -= 16
        }

        return ctx.makeImage()
    }

    private func captureCGImage(from tex: MTLTexture, maxDimension: Int) -> CGImage? {
        guard let ci = CIImage(mtlTexture: tex, options: [.colorSpace: colorSpace]) else { return nil }
        let w = CGFloat(tex.width), h = CGFloat(tex.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(w, h))
        let upright = ci.transformed(by: CGAffineTransform(scaleX: scale, y: -scale).translatedBy(x: 0, y: -h))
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
        if isRunning { statusBadge = "AI · THINK…" }
        else if lastError != nil { statusBadge = "AI · ERR" }
        else if runCount > 0 { statusBadge = "AI · #\(runCount) (\(lastLatencyMs)ms)" }
        else { statusBadge = "AI · \(roleName.prefix(6).uppercased())" }
    }
}
