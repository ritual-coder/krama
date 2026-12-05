import CoreGraphics
import Foundation
import KramaCommands
import KramaCore
import KramaRender

extension AppDelegate {
    /// Phase 12: Local AI (`krm ai ...`), MLXNode, VisionPoseNode, AgentNode, Role Profiles, and Moodboard AI Style Context.
    func registerPhase12Commands(_ view: CanvasView) {
        registry.registerAsync(CommandSpec(
            "ai",
            "Local AI engine & Phase 12 nodes: status, models, probe, endpoint, model, roles, prompt, run, board-context",
            params: [
                CommandParam("action", .string, required: false, "status (default), models, probe, endpoint, model, roles, prompt, run, or board-context"),
                CommandParam("target", .string, required: false, "prompt text, endpoint URL, model ID, agent node name, or moodboard group"),
                CommandParam("node", .string, required: false, "optional texture node to attach as image context (for prompt)"),
                CommandParam("role", .string, required: false, "optional role profile name (Vision Critic, Shader Co-Pilot, 3D/CAD Technical Director, Show Control Automator)"),
                CommandParam("board", .bool, required: false, "attach Moodboard AI Style Context (default false for CLI prompt)"),
            ],
            effect: .externalSideEffect
        )) { [weak self] args in
            guard let self else { return .null }
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            let target = args["target"]?.stringValue ?? ""

            switch action {
            case "status", "probe", "":
                let cfg = await MainActor.run { (endpoint: view.config.localAIEndpoint, apiKey: view.config.localAIAPIKey, model: view.config.localAIModel, maxTokens: view.config.localAIMaxTokens) }
                let probe = await LocalAIClient.probeServer(configuredEndpoint: cfg.endpoint, apiKey: cfg.apiKey)
                let cached = LocalAIClient.scanCachedLocalModels()
                return .object([
                    "configured_endpoint": .string(cfg.endpoint),
                    "api_key_set": .bool(!cfg.apiKey.isEmpty),
                    "configured_model": .string(cfg.model),
                    "max_tokens": .number(Double(cfg.maxTokens)),
                    "reachable": .bool(probe.reachable),
                    "active_endpoint": .string(probe.endpoint),
                    "server": .string(probe.serverLabel),
                    "loaded_models": .array(probe.loadedModels.map { .string($0.id) }),
                    "cached_models_count": .number(Double(cached.count)),
                    "cached_mlx_vision": .array(cached.filter { $0.isMLX && $0.isVision }.prefix(8).map { .string($0.id) }),
                    "error": probe.error.map(JSONValue.string) ?? .null,
                ])

            case "models":
                let (endpoint, apiKey) = await MainActor.run { (view.config.localAIEndpoint, view.config.localAIAPIKey) }
                let probe = await LocalAIClient.probeServer(configuredEndpoint: endpoint, apiKey: apiKey)
                let cached = LocalAIClient.scanCachedLocalModels()
                let encodeModel: (LocalAIModelInfo) -> JSONValue = { m in
                    .object([
                        "id": .string(m.id),
                        "source": .string(m.source),
                        "vision": .bool(m.isVision),
                        "mlx": .bool(m.isMLX),
                        "path": m.localPath.map(JSONValue.string) ?? .null,
                    ])
                }
                return .object([
                    "server_reachable": .bool(probe.reachable),
                    "server_endpoint": .string(probe.endpoint),
                    "loaded": .array(probe.loadedModels.map(encodeModel)),
                    "cached": .array(cached.map(encodeModel)),
                ])

            case "endpoint":
                guard !target.isEmpty else {
                    return await MainActor.run { .string(view.config.localAIEndpoint) }
                }
                return await MainActor.run {
                    var next = view.config
                    next.localAIEndpoint = target
                    self.applyNewConfig(next, saveToFile: true)
                    return .string(view.config.localAIEndpoint)
                }

            case "api-key", "apikey", "key":
                return await MainActor.run {
                    var next = view.config
                    next.localAIAPIKey = target
                    self.applyNewConfig(next, saveToFile: true)
                    return .string(target.isEmpty ? "cleared local AI API key" : "saved local AI API key")
                }

            case "model":
                guard !target.isEmpty else {
                    return await MainActor.run { .string(view.config.localAIModel) }
                }
                return await MainActor.run {
                    var next = view.config
                    next.localAIModel = target
                    self.applyNewConfig(next, saveToFile: true)
                    return .string(view.config.localAIModel)
                }

            case "roles":
                return .array(LocalAIRoleProfile.builtIn.map { r in
                    .object([
                        "id": .string(r.id),
                        "name": .string(r.name),
                        "temperature": .number(r.temperature),
                        "allowed_commands": .array(r.allowedCommands.map(JSONValue.string)),
                        "system_prompt": .string(r.systemPrompt),
                    ])
                })

            case "board-context":
                let ctx = await MainActor.run {
                    LocalAIStyleContext.fromMoodboard(
                        view.moodboard,
                        selectedIDs: self.moodboardModel.selectedIDs,
                        groupFilter: target.isEmpty ? nil : target
                    )
                }
                return .object([
                    "items": .number(Double(ctx.itemCount)),
                    "palette": .array(ctx.paletteHexes.map(JSONValue.string)),
                    "images_attached": .number(Double(ctx.referenceImagesBase64.count)),
                    "summary": .string(ctx.summaryText),
                ])

            case "run":
                return try await MainActor.run {
                    let targetID: NodeID
                    if target.isEmpty {
                        guard let first = view.allPanes.first(where: { view.panes[$0] is AgentNode || view.panes[$0] is MLXNode }) else {
                            throw CommandError("no AgentNode or MLXNode in graph — add one with `krm node add agent` or `krm node add mlx`")
                        }
                        targetID = first
                    } else {
                        targetID = try view.node(named: target)
                    }
                    if let agent = view.panes[targetID] as? AgentNode {
                        agent.runNow()
                        return .string("triggered AgentNode \(view.graph.snapshot.nodes[targetID]?.name ?? target)")
                    }
                    if let mlx = view.panes[targetID] as? MLXNode {
                        mlx.triggerVLMCaptionNow()
                        return .string("triggered MLXNode VLM caption on \(view.graph.snapshot.nodes[targetID]?.name ?? target)")
                    }
                    throw CommandError("'\(target)' is not an AgentNode or MLXNode")
                }

            case "prompt":
                guard !target.isEmpty else { throw CommandError("usage: krm ai prompt \"<prompt>\" [--node <name>] [--role <role>] [--board]") }
                let roleName = args["role"]?.stringValue ?? "Custom"
                let includeBoard = args["board"] == .bool(true)
                let nodeName = args["node"]?.stringValue
                let (cfg, styleCtx, nodeImageB64) = await MainActor.run { () -> ((String, String, String, Int), LocalAIStyleContext, String?) in
                    let c = (view.config.localAIEndpoint, view.config.localAIAPIKey, view.config.localAIModel, view.config.localAIMaxTokens)
                    let style = includeBoard
                        ? LocalAIStyleContext.fromMoodboard(view.moodboard, selectedIDs: self.moodboardModel.selectedIDs)
                        : LocalAIStyleContext()
                    var imgB64: String?
                    if let n = nodeName, !n.isEmpty,
                       let id = try? view.node(named: n),
                       let tex = view.panes[id]?.outputTexture,
                       let cg = view.captureTextureThumbnailCGImage(tex, maxDimension: 512) {
                        imgB64 = LocalAIStyleContext.encodeJPEGBase64(cgImage: cg, quality: 0.78)
                    }
                    return (c, style, imgB64)
                }
                let role = LocalAIRoleProfile.named(roleName)
                var images: [String] = []
                if let img = nodeImageB64 { images.append(img) }
                images.append(contentsOf: styleCtx.referenceImagesBase64.prefix(2))
                var fullPrompt = target
                if !styleCtx.summaryText.isEmpty { fullPrompt += "\n\n\(styleCtx.summaryText)" }

                let res = try await LocalAIClient.complete(
                    prompt: fullPrompt,
                    systemPrompt: role.systemPrompt,
                    imagesBase64: images,
                    model: cfg.2,
                    configuredEndpoint: cfg.0,
                    apiKey: cfg.1,
                    temperature: role.temperature,
                    maxTokens: cfg.3
                )
                return .object([
                    "text": .string(res.text),
                    "model": .string(res.model),
                    "endpoint": .string(res.endpoint),
                    "latency_ms": .number(Double(res.latencyMs)),
                    "scalar": res.extractedScalar.map(JSONValue.number) ?? .null,
                ])

            default:
                throw CommandError("ai action must be status, models, probe, endpoint, model, roles, prompt, run, or board-context")
            }
        }
    }

    /// Executes parsed Studio Actions emitted by a Local AI (`AgentNode`) directly on the live Krama workspace:
    /// safe `krm` commands via `CommandRegistry`, live shader creation/in-place editing with compile verification,
    /// and Moodboard swatches + live `RampNode` gradients.
    @MainActor
    func executeLocalAIActions(
        _ actions: [LocalAIStudioAction],
        preferredShaderPath: String?,
        in view: CanvasView
    ) async -> AgentNode.ActionExecutionReport {
        var logs: [String] = []
        var compileErr: String?
        var failedShaderSource: String?
        var modifiedShaderPath: String?

        if view.showModeState.isActive {
            return AgentNode.ActionExecutionReport(logLines: ["Blocked: Show Mode is locked"])
        }

        for action in actions {
            switch action {
            case .command(let verb, let tokens, let rawLine):
                guard LocalAIActionParser.safeCommands.contains(verb),
                      let spec = registry.specs.first(where: { $0.name == verb }) else {
                    logs.append("skipped unsafe/unknown: \(verb)")
                    continue
                }
                let args = Self.mapPositionalTokens(tokens, to: spec)
                do {
                    let res = try await registry.callAsync(verb, args)
                    let shortRes: String = switch res {
                    case .string(let s): String(s.prefix(48))
                    case .number(let n): String(format: "%.2f", n)
                    case .bool(let b): b ? "true" : "false"
                    default: "ok"
                    }
                    logs.append("\(rawLine) → \(shortRes)")
                } catch {
                    logs.append("ERR \(rawLine): \(error)")
                }

            case .shader(let ext, let code):
                let fm = FileManager.default
                let existingShaderNode: ShaderNode? = preferredShaderPath.flatMap { pref in
                    view.allPanes.compactMap({ view.panes[$0] as? ShaderNode }).first(where: { $0.url.path == pref })
                }
                let checkExt: String
                if let existing = existingShaderNode {
                    let e = existing.url.pathExtension.lowercased()
                    checkExt = ["fs", "glsl", "metal"].contains(e) ? e : "glsl"
                } else {
                    checkExt = ["fs", "glsl", "metal"].contains(ext) ? ext : "fs"
                }

                // 1. ALWAYS validate in a temporary file FIRST so a failing AI edit NEVER corrupts a working shader on disk!
                let checkURL = fm.temporaryDirectory.appendingPathComponent("krama_ai_check_\(UUID().uuidString).\(checkExt)")
                defer { try? fm.removeItem(at: checkURL) }
                do {
                    try code.write(to: checkURL, atomically: true, encoding: .utf8)
                    do {
                        _ = try ShaderNode.check(url: checkURL, context: view.context)
                        compileErr = nil
                        failedShaderSource = nil
                    } catch {
                        compileErr = "\(error)"
                        failedShaderSource = code
                        logs.append("shader compile failed (original untouched, repairing…): \(compileErr!)")
                        continue
                    }

                    // 2. Compiled cleanly! Now safely backup (if editing) and commit to the real shader file.
                    let targetURL: URL
                    if let existing = existingShaderNode {
                        targetURL = existing.url
                        let bakURL = LocalAIClient.kramaModelsDirectory
                            .deletingLastPathComponent()
                            .appendingPathComponent("ai-shader-backups", isDirectory: true)
                        try? fm.createDirectory(at: bakURL, withIntermediateDirectories: true)
                        if let old = try? String(contentsOf: targetURL, encoding: .utf8) {
                            let ts = Int(Date().timeIntervalSince1970)
                            try? old.write(to: bakURL.appendingPathComponent("\(ts)_\(targetURL.lastPathComponent)"), atomically: true, encoding: .utf8)
                        }
                        try code.write(to: targetURL, atomically: true, encoding: .utf8)
                        modifiedShaderPath = targetURL.path
                        existing.reloadFile()
                        view.needsPresent = true
                        logs.append("updated shader \(targetURL.lastPathComponent) (compiled OK)")
                    } else {
                        let dir = LocalAIClient.kramaModelsDirectory
                            .deletingLastPathComponent()
                            .appendingPathComponent("ai-shaders", isDirectory: true)
                        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        let ts = Int(Date().timeIntervalSince1970)
                        targetURL = dir.appendingPathComponent("ai_shader_\(ts).\(checkExt)")
                        try code.write(to: targetURL, atomically: true, encoding: .utf8)
                        modifiedShaderPath = targetURL.path
                        let created = try view.preview(path: targetURL.path)
                        logs.append("created live shader \(created) (compiled OK)")
                    }
                } catch {
                    logs.append("ERR shader write: \(error)")
                }

            case .palette(let colors):
                guard !colors.isEmpty else { continue }
                for hex in colors.prefix(8) {
                    _ = view.moodboard.addSwatch(hex: hex, title: hex)
                }
                refreshBoard()
                if let rampName = try? sendPaletteToRamp(colors) {
                    logs.append("created \(colors.count) swatches + Ramp '\(rampName)'")
                } else {
                    logs.append("created \(colors.count) Moodboard swatches")
                }
            }
        }

        refreshStudio()
        refreshInspector()
        refreshPatchbay()
        refreshBoard()
        return AgentNode.ActionExecutionReport(
            logLines: logs,
            shaderCompileError: compileErr,
            failedShaderSource: failedShaderSource,
            modifiedShaderPath: modifiedShaderPath
        )
    }

    /// Maps positional & `--flag value` CLI tokens onto a `CommandSpec`'s named parameters.
    private static func mapPositionalTokens(_ tokens: [String], to spec: CommandSpec) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        var positional: [String] = []
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok.hasPrefix("--") {
                let key = String(tok.dropFirst(2))
                if let param = spec.params.first(where: { $0.name == key }) {
                    if param.kind == .bool {
                        if i + 1 < tokens.count && ["true", "false", "1", "0"].contains(tokens[i + 1].lowercased()) {
                            result[key] = .bool(["true", "1"].contains(tokens[i + 1].lowercased()))
                            i += 2
                        } else {
                            result[key] = .bool(true)
                            i += 1
                        }
                        continue
                    } else if i + 1 < tokens.count {
                        result[key] = coerceToken(tokens[i + 1], kind: param.kind)
                        i += 2
                        continue
                    }
                }
            }
            positional.append(tok)
            i += 1
        }
        var pIdx = 0
        for param in spec.params where result[param.name] == nil {
            guard pIdx < positional.count else { break }
            result[param.name] = coerceToken(positional[pIdx], kind: param.kind)
            pIdx += 1
        }
        return result
    }

    private static func coerceToken(_ raw: String, kind: CommandParam.Kind) -> JSONValue {
        switch kind {
        case .number:
            if let d = Double(raw) { return .number(d) }
            return .string(raw)
        case .bool:
            let l = raw.lowercased()
            return .bool(l == "true" || l == "1" || l == "on" || l == "yes")
        case .string, .path:
            return .string(raw)
        }
    }
}
