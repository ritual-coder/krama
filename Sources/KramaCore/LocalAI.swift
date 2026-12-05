import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Local AI Models, Roles & Style Context (KRAMA_SPEC.md Phase 12.1 & 12.2)

/// Supported local inference server presets (all OpenAI-compatible `/v1/chat/completions` + `/v1/models`).
public enum LocalAIBackendPreset: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case omlx = "omlx"
    case lmStudio = "lmstudio"
    case mlxServer = "mlx-server"
    case ollama = "ollama"
    case custom = "custom"

    public var defaultBaseURL: String {
        switch self {
        case .auto, .omlx: "http://127.0.0.1:8000/v1"
        case .lmStudio: "http://127.0.0.1:1234/v1"
        case .mlxServer: "http://127.0.0.1:8080/v1"
        case .ollama: "http://127.0.0.1:11434/v1"
        case .custom: "http://127.0.0.1:8000/v1"
        }
    }

    public static let probeCandidates: [(name: String, baseURL: String)] = [
        ("oMLX / MLX", "http://127.0.0.1:8000/v1"),
        ("LM Studio", "http://127.0.0.1:1234/v1"),
        ("MLX Server / krama-mlx", "http://127.0.0.1:8080/v1"),
        ("Ollama", "http://127.0.0.1:11434/v1"),
    ]
}

/// Discovered local model (from a running local server, `~/.cache/huggingface/hub`, or `~/Library/Application Support/Krama/models`).
public struct LocalAIModelInfo: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var displayName: String
    public var source: String          // "server", "huggingface-mlx", "krama-models", "coreml"
    public var isVision: Bool
    public var isMLX: Bool
    public var localPath: String?

    public init(
        id: String,
        displayName: String,
        source: String,
        isVision: Bool = false,
        isMLX: Bool = false,
        localPath: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.source = source
        self.isVision = isVision
        self.isMLX = isMLX
        self.localPath = localPath
    }
}

/// Role profile for `AgentNode` & local studio assistants (`KRAMA_SPEC.md` §9.5, Phase 12.2).
public struct LocalAIRoleProfile: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var name: String
    public var systemPrompt: String
    public var allowedCommands: [String]
    public var temperature: Double

    public init(
        id: String,
        name: String,
        systemPrompt: String,
        allowedCommands: [String] = [],
        temperature: Double = 0.4
    ) {
        self.id = id
        self.name = name
        self.systemPrompt = systemPrompt
        self.allowedCommands = allowedCommands
        self.temperature = temperature
    }

    public static let builtIn: [LocalAIRoleProfile] = [
        LocalAIRoleProfile(
            id: "vision-critic",
            name: "Vision Critic",
            systemPrompt: "You are a concise real-time visual director inside Krama Studio. Analyze the provided image(s) and moodboard style context in 2-4 crisp bullet points: lighting, composition, color palette, and one concrete tweak. If asked for a score, include a 0.0-1.0 number.",
            allowedCommands: ["set", "board"],
            temperature: 0.35
        ),
        LocalAIRoleProfile(
            id: "shader-copilot",
            name: "Shader Co-Pilot",
            systemPrompt: "You are an expert GLSL/ISF/Metal shader programmer inside Krama Studio. Given the current frame, shader diagnostics, or prompt, propose minimal, real-time 60fps shader edits, uniform tweaks, or color grading improvements concisely.",
            allowedCommands: ["set", "connect", "shader", "board"],
            temperature: 0.25
        ),
        LocalAIRoleProfile(
            id: "cad-td",
            name: "3D/CAD Technical Director",
            systemPrompt: "You are a 3D & spatial lighting Technical Director inside Krama Studio. Inspect camera framing, materials, instancing, and lighting balance, and suggest exact parameter adjustments or USD/geometry fixes.",
            allowedCommands: ["set", "cam", "light", "board"],
            temperature: 0.3
        ),
        LocalAIRoleProfile(
            id: "show-automator",
            name: "Show Control Automator",
            systemPrompt: "You are a live-show automation engineer inside Krama Studio. Turn sensor/audio/visual cues into crisp cue transitions, timeline trigger ideas, or normalized 0.0-1.0 control signals.",
            allowedCommands: ["cue", "timeline", "set", "patch", "board"],
            temperature: 0.2
        ),
        LocalAIRoleProfile(
            id: "custom",
            name: "Custom",
            systemPrompt: "You are a helpful local AI assistant running inside Krama Studio. Be concise, accurate, and practical.",
            allowedCommands: [],
            temperature: 0.5
        ),
    ]

    public static func named(_ nameOrID: String) -> LocalAIRoleProfile {
        let q = nameOrID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return builtIn.first(where: { $0.id.lowercased() == q || $0.name.lowercased() == q }) ?? builtIn[0]
    }
}

/// Visual style & text context extracted from the user's Moodboard (`KRAMA_SPEC.md` Phase 12.2).
public struct LocalAIStyleContext: Sendable, Equatable {
    public var summaryText: String
    public var paletteHexes: [String]
    public var referenceImagesBase64: [String]  // JPEG base64 (without `data:` prefix)
    public var itemCount: Int

    public init(
        summaryText: String = "",
        paletteHexes: [String] = [],
        referenceImagesBase64: [String] = [],
        itemCount: Int = 0
    ) {
        self.summaryText = summaryText
        self.paletteHexes = paletteHexes
        self.referenceImagesBase64 = referenceImagesBase64
        self.itemCount = itemCount
    }

    public var isEmpty: Bool {
        summaryText.isEmpty && paletteHexes.isEmpty && referenceImagesBase64.isEmpty
    }

    /// Builds multimodal AI style context from selected Moodboard items (or a named group, or all items if none specified).
    public static func fromMoodboard(
        _ state: MoodboardState,
        selectedIDs: Set<String> = [],
        groupFilter: String? = nil,
        maxImages: Int = 3,
        maxDimension: Int = 512
    ) -> LocalAIStyleContext {
        let candidates: [MoodboardItem]
        if let group = groupFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
            candidates = state.items.filter { $0.groupName?.caseInsensitiveCompare(group) == .orderedSame }
        } else if !selectedIDs.isEmpty {
            candidates = state.items.filter { selectedIDs.contains($0.id) }
        } else {
            candidates = state.items
        }
        guard !candidates.isEmpty else { return LocalAIStyleContext() }

        var notes: [String] = []
        var hexes: [String] = []
        var imagesB64: [String] = []

        for item in candidates {
            if let hex = item.colorHex, !hex.isEmpty, !hexes.contains(hex) { hexes.append(hex) }
            for p in item.palette where !hexes.contains(p) { hexes.append(p) }
            switch item.kind {
            case .note:
                let body = (item.noteText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { notes.append("[\(item.title)] \(body)") }
            case .swatch:
                notes.append("Swatch \(item.title): \(item.colorHex ?? "")")
            case .image:
                notes.append("Reference image: \(item.title)")
                if imagesB64.count < maxImages, let b64 = loadDownsampledJPEGBase64(from: item, maxDimension: maxDimension) {
                    imagesB64.append(b64)
                }
            default:
                notes.append("\(item.kind.rawValue): \(item.title)")
            }
        }

        var summaryParts: [String] = []
        if !hexes.isEmpty {
            summaryParts.append("Moodboard Palette: \(hexes.prefix(8).joined(separator: ", "))")
        }
        if !notes.isEmpty {
            summaryParts.append("Moodboard Context:\n" + notes.prefix(8).map { "- \($0)" }.joined(separator: "\n"))
        }
        return LocalAIStyleContext(
            summaryText: summaryParts.joined(separator: "\n"),
            paletteHexes: Array(hexes.prefix(12)),
            referenceImagesBase64: imagesB64,
            itemCount: candidates.count
        )
    }

    private static func loadDownsampledJPEGBase64(from item: MoodboardItem, maxDimension: Int) -> String? {
        let source: CGImageSource?
        if let embedded = item.embeddedBase64, let data = Data(base64Encoded: embedded) {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else if let path = item.filePath, FileManager.default.isReadableFile(atPath: path) {
            source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
        } else {
            source = nil
        }
        guard let src = source else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return encodeJPEGBase64(cgImage: cg, quality: 0.78)
    }

    public static func encodeJPEGBase64(cgImage: CGImage, quality: Double = 0.78) -> String? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }
}

/// Result returned from a local LLM / VLM completion call.
public struct LocalAICompletionResult: Sendable, Equatable {
    public var text: String
    public var model: String
    public var endpoint: String
    public var latencyMs: Int
    public var extractedScalar: Double?

    public init(text: String, model: String, endpoint: String, latencyMs: Int, extractedScalar: Double? = nil) {
        self.text = text
        self.model = model
        self.endpoint = endpoint
        self.latencyMs = latencyMs
        self.extractedScalar = extractedScalar
    }
}

public struct LocalAIServerProbe: Sendable, Equatable {
    public var reachable: Bool
    public var endpoint: String
    public var serverLabel: String
    public var loadedModels: [LocalAIModelInfo]
    public var error: String?

    public init(reachable: Bool, endpoint: String, serverLabel: String, loadedModels: [LocalAIModelInfo], error: String? = nil) {
        self.reachable = reachable
        self.endpoint = endpoint
        self.serverLabel = serverLabel
        self.loadedModels = loadedModels
        self.error = error
    }
}

/// Local AI discovery & OpenAI-compatible local inference client (LM Studio, MLX-LM / MLX-VLM / `krama-mlx`, Ollama).
/// Runs all disk scans & HTTP calls safely off the main thread so 60fps Metal rendering never stalls.
public enum LocalAIClient {
    /// Directory where Krama users can drop custom CoreML (`.mlpackage` / `.mlmodelc`) or MLX models.
    public static var kramaModelsDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Krama/models", isDirectory: true)
    }

    /// Scans local HuggingFace MLX cache (`~/.cache/huggingface/hub`) and Krama's support models folder.
    public static func scanCachedLocalModels() -> [LocalAIModelInfo] {
        let fm = FileManager.default
        var results: [LocalAIModelInfo] = []
        var seen: Set<String> = []

        // 1. Krama Support Models (`~/Library/Application Support/Krama/models`)
        let kramaDir = kramaModelsDirectory
        if let entries = try? fm.contentsOfDirectory(at: kramaDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                let ext = url.pathExtension.lowercased()
                let isCoreML = ext == "mlpackage" || ext == "mlmodelc" || ext == "mlmodel"
                let isVis = Self.looksLikeVisionModel(name)
                let isMLX = name.lowercased().contains("mlx") || !isCoreML
                let id = isCoreML ? "coreml:\(name)" : name
                guard seen.insert(id).inserted else { continue }
                results.append(LocalAIModelInfo(
                    id: id,
                    displayName: name,
                    source: isCoreML ? "coreml" : "krama-models",
                    isVision: isVis || isCoreML,
                    isMLX: isMLX,
                    localPath: url.path
                ))
            }
        }

        // 2. HuggingFace Hub cache (`~/.cache/huggingface/hub/models--<org>--<repo>`)
        let hfDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: hfDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let raw = url.lastPathComponent
                guard raw.hasPrefix("models--") else { continue }
                let repo = raw.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/")
                guard !repo.isEmpty, seen.insert(repo).inserted else { continue }
                let lower = repo.lowercased()
                let isMLX = lower.contains("mlx")
                let isVis = Self.looksLikeVisionModel(repo)
                results.append(LocalAIModelInfo(
                    id: repo,
                    displayName: repo,
                    source: isMLX ? "huggingface-mlx" : "huggingface",
                    isVision: isVis,
                    isMLX: isMLX,
                    localPath: url.path
                ))
            }
        }

        // 3. LM Studio models (`~/.lmstudio/models` or `~/.cache/lm-studio/models`)
        for rel in [".lmstudio/models", ".cache/lm-studio/models"] {
            let lmsDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(rel, isDirectory: true)
            guard let orgs = try? fm.contentsOfDirectory(at: lmsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for orgURL in orgs {
                guard let repos = try? fm.contentsOfDirectory(at: orgURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                for repoURL in repos {
                    let repo = "\(orgURL.lastPathComponent)/\(repoURL.lastPathComponent)"
                    guard seen.insert(repo).inserted else { continue }
                    let lower = repo.lowercased()
                    results.append(LocalAIModelInfo(
                        id: repo,
                        displayName: repo,
                        source: "lmstudio-disk",
                        isVision: Self.looksLikeVisionModel(repo),
                        isMLX: lower.contains("mlx"),
                        localPath: repoURL.path
                    ))
                }
            }
        }

        // Prefer MLX + Vision models at the top for creative studio workflows.
        return results.sorted { a, b in
            if a.isMLX != b.isMLX { return a.isMLX }
            if a.isVision != b.isVision { return a.isVision }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    public static func looksLikeVisionModel(_ name: String) -> Bool {
        let l = name.lowercased()
        return l.contains("-vl") || l.contains("vl-") || l.contains("vision") || l.contains("llava")
            || l.contains("qwen2.5-vl") || l.contains("qwen3-vl") || l.contains("qwen3vl")
            || l.contains("pixtral") || l.contains("gemma-3") || l.contains("internvl")
            || l.contains("minicpm-v") || l.contains("paligemma") || l.contains("smolvlm")
    }

    public static func looksLikeEmbeddingModel(_ name: String) -> Bool {
        let l = name.lowercased()
        return l.contains("embed") || l.contains("bge-") || l.contains("minilm") || l.contains("rerank")
    }

    /// Reconciles a configured model name (e.g. HuggingFace repo `mlx-community/Qwen3.8-27B-4bit`)
    /// against the exact model IDs actually loaded on the local server (e.g. `Qwen3.8-27B-MLX-4bit`),
    /// avoiding HTTP 404 mismatches on oMLX / LM Studio / Ollama.
    public static func resolveModelID(
        preferred: String,
        loadedModels: [LocalAIModelInfo],
        preferVision: Bool
    ) -> String {
        let chatModels = loadedModels.filter { !looksLikeEmbeddingModel($0.id) }
        let pool = chatModels.isEmpty ? loadedModels : chatModels
        let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty || trimmed.lowercased() == "auto" {
            if preferVision, let vlm = pool.first(where: \.isVision) { return vlm.id }
            return pool.first?.id ?? "local-model"
        }

        // 1. Exact case-insensitive match on loaded server models
        if let exact = loadedModels.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact.id
        }

        // 2. Basename match after stripping org prefix (`org/repo` -> `repo`)
        let prefBase = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        if let byBase = pool.first(where: {
            let loadedBase = $0.id.split(separator: "/").last.map(String.init) ?? $0.id
            return loadedBase.caseInsensitiveCompare(prefBase) == .orderedSame
        }) {
            return byBase.id
        }

        // 3. Token-overlap fuzzy match (e.g. `mlx-community/Qwen3.8-27B-4bit` <-> `Qwen3.8-27B-MLX-4bit`)
        let tokenize: (String) -> Set<String> = { s in
            let base = s.split(separator: "/").last.map(String.init) ?? s
            return Set(base.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." }).map(String.init))
        }
        let prefTokens = tokenize(trimmed)
        if !prefTokens.isEmpty,
           let best = pool
            .map({ (model: $0, score: tokenize($0.id).intersection(prefTokens).count) })
            .filter({ $0.score >= 2 })
            .max(by: { $0.score < $1.score }) {
            return best.model.id
        }

        // 4. If server has loaded chat models and user picked an unloaded HF cache entry, fall back to the active loaded chat model
        if let fallback = (preferVision ? pool.first(where: \.isVision) : nil) ?? pool.first {
            return fallback.id
        }
        return trimmed
    }

    /// Normalizes a user-provided local AI base URL so it cleanly ends with `/v1` when appropriate.
    public static func normalizedBaseURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else {
            return LocalAIBackendPreset.omlx.defaultBaseURL
        }
        var url = trimmed
        while url.hasSuffix("/") { url.removeLast() }
        if !url.hasPrefix("http://") && !url.hasPrefix("https://") {
            url = "http://\(url)"
        }
        if !url.hasSuffix("/v1") && !url.contains("/v1/") {
            url += "/v1"
        }
        return url
    }

    /// Probes the configured endpoint (or auto-probes oMLX :8000, LM Studio :1234, MLX :8080, Ollama :11434) for running local models.
    public static func probeServer(configuredEndpoint: String, apiKey: String = "") async -> LocalAIServerProbe {
        let trimmed = configuredEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets: [(name: String, baseURL: String)]
        if trimmed.isEmpty || trimmed.lowercased() == "auto" {
            targets = LocalAIBackendPreset.probeCandidates
        } else {
            targets = [("Custom", normalizedBaseURL(trimmed))]
        }

        var lastError = "No local OpenAI-compatible AI server detected on 127.0.0.1 (ports 8000, 1234, 8080, 11434)"
        for target in targets {
            do {
                let models = try await fetchServerModels(baseURL: target.baseURL, apiKey: apiKey, timeout: 1.5)
                return LocalAIServerProbe(
                    reachable: true,
                    endpoint: target.baseURL,
                    serverLabel: target.name,
                    loadedModels: models,
                    error: nil
                )
            } catch let err as NSError where err.code == 401 || err.code == 403 {
                return LocalAIServerProbe(
                    reachable: false,
                    endpoint: target.baseURL,
                    serverLabel: target.name,
                    loadedModels: [],
                    error: "\(target.name) (\(target.baseURL)) is running, but requires an API key — paste it into Settings › Agents › Local AI › API Key."
                )
            } catch {
                lastError = "\(target.name) (\(target.baseURL)): \(error.localizedDescription)"
            }
        }
        return LocalAIServerProbe(
            reachable: false,
            endpoint: targets.first?.baseURL ?? LocalAIBackendPreset.omlx.defaultBaseURL,
            serverLabel: "Offline",
            loadedModels: [],
            error: lastError
        )
    }

    public static func fetchServerModels(baseURL: String, apiKey: String = "", timeout: TimeInterval = 2.0) async throws -> [LocalAIModelInfo] {
        guard let url = URL(string: "\(baseURL)/models") else {
            throw NSError(domain: "KramaLocalAI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL \(baseURL)"])
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let bodyMsg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "KramaLocalAI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(bodyMsg.prefix(160))"])
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            let lower = id.lowercased()
            return LocalAIModelInfo(
                id: id,
                displayName: id,
                source: "server",
                isVision: looksLikeVisionModel(id),
                isMLX: lower.contains("mlx") || lower.contains("4bit") || lower.contains("8bit"),
                localPath: nil
            )
        }
    }

    /// Calls a local OpenAI-compatible `/v1/chat/completions` endpoint with optional multimodal JPEG base64 images.
    public static func complete(
        prompt: String,
        systemPrompt: String? = nil,
        imagesBase64: [String] = [],
        model preferredModel: String = "",
        configuredEndpoint: String = "auto",
        apiKey: String = "",
        temperature: Double = 0.35,
        maxTokens: Int = 384,
        timeout: TimeInterval = 45.0
    ) async throws -> LocalAICompletionResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let probe = await probeServer(configuredEndpoint: configuredEndpoint, apiKey: apiKey)
        guard probe.reachable else {
            throw NSError(
                domain: "KramaLocalAI",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: probe.error ?? "Local AI server unreachable. Start oMLX (:8000), LM Studio (:1234), MLX server (:8080), or Ollama (:11434)."]
            )
        }

        let chatModels = probe.loadedModels.filter { !looksLikeEmbeddingModel($0.id) }
        let resolvedModel = Self.resolveModelID(
            preferred: preferredModel,
            loadedModels: probe.loadedModels,
            preferVision: !imagesBase64.isEmpty
        )

        guard let url = URL(string: "\(probe.endpoint)/chat/completions") else {
            throw NSError(domain: "KramaLocalAI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid completions URL"])
        }

        let effectiveMaxTokens = max(64, min(maxTokens, 8192))
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        func buildMessages(includeImages: Bool) -> [[String: Any]] {
            var msgs: [[String: Any]] = []
            if let sys = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !sys.isEmpty {
                msgs.append(["role": "system", "content": sys])
            }
            if !includeImages || imagesBase64.isEmpty {
                msgs.append(["role": "user", "content": prompt])
            } else {
                var parts: [[String: Any]] = [["type": "text", "text": prompt]]
                for b64 in imagesBase64 {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:image/jpeg;base64,\(b64)"],
                    ])
                }
                msgs.append(["role": "user", "content": parts])
            }
            return msgs
        }

        func sendChatRequest(modelID: String, disableThinking: Bool, includeImages: Bool) async throws -> (Data, HTTPURLResponse?) {
            var body: [String: Any] = [
                "model": modelID,
                "messages": buildMessages(includeImages: includeImages),
                "temperature": temperature,
                "max_tokens": effectiveMaxTokens,
                "stream": false,
            ]
            if disableThinking {
                // Prevents Qwen3 / thinking models on oMLX & MLX-LM from burning all max_tokens inside hidden reasoning_content.
                body["chat_template_kwargs"] = ["enable_thinking": false]
            }
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !trimmedKey.isEmpty {
                req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (d, r) = try await URLSession.shared.data(for: req)
            return (d, r as? HTTPURLResponse)
        }

        var activeModel = resolvedModel
        var attachImages = !imagesBase64.isEmpty && looksLikeVisionModel(activeModel)
        var (data, http) = try await sendChatRequest(modelID: activeModel, disableThinking: true, includeImages: attachImages)
        if let code = http?.statusCode, code == 404,
           let fallback = (imagesBase64.isEmpty ? nil : chatModels.first(where: \.isVision)) ?? chatModels.first,
           fallback.id != activeModel {
            // If a cached HuggingFace ID wasn't loaded on the server, seamlessly fall back to the active loaded chat model.
            activeModel = fallback.id
            attachImages = !imagesBase64.isEmpty && looksLikeVisionModel(activeModel)
            (data, http) = try await sendChatRequest(modelID: activeModel, disableThinking: true, includeImages: attachImages)
        }
        if let code = http?.statusCode, code == 400 || code == 422 {
            // Some strict OpenAI-compatible servers reject unknown `chat_template_kwargs` or images on text models — retry cleanly.
            (data, http) = try await sendChatRequest(modelID: activeModel, disableThinking: false, includeImages: false)
        }
        if let http, !(200...299).contains(http.statusCode) {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "KramaLocalAI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Local AI HTTP \(http.statusCode): \(errText.prefix(240))"])
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw NSError(domain: "KramaLocalAI", code: -3, userInfo: [NSLocalizedDescriptionKey: "Malformed response from local AI server"])
        }

        let rawContent: String
        if let text = message["content"] as? String {
            rawContent = text
        } else if let parts = message["content"] as? [[String: Any]] {
            rawContent = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        } else {
            rawContent = ""
        }
        let reasoningFallback = ((message["reasoning_content"] as? String)
            ?? (message["reasoning"] as? String)
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let cleaned = extractCleanResponse(content: rawContent, reasoningFallback: reasoningFallback)
        let latencyMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
        return LocalAICompletionResult(
            text: cleaned,
            model: (root["model"] as? String) ?? resolvedModel,
            endpoint: probe.endpoint,
            latencyMs: latencyMs,
            extractedScalar: extractFirstNormalizedScalar(from: cleaned)
        )
    }

    /// Strips `<think>...</think>` blocks emitted by reasoning models (e.g. Qwen3-Thinking) so node outputs stay clean.
    public static func stripThinkingTags(_ text: String) -> String {
        var out = text
        while let start = out.range(of: "<think>") {
            if let end = out.range(of: "</think>", range: start.upperBound..<out.endIndex) {
                out.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                // Unclosed `<think>` (model hit max_tokens while thinking): drop tag so fallback text stays readable.
                out.removeSubrange(start)
            }
        }
        return out
    }

    /// Produces a non-empty user-visible response even if a reasoning model returned only `reasoning_content` or unclosed `<think>`.
    public static func extractCleanResponse(content: String, reasoningFallback: String) -> String {
        let stripped = stripThinkingTags(content).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { return stripped }
        if !reasoningFallback.isEmpty {
            return "[Thinking output — raise Max Tokens in Settings › Agents if truncated]\n" + reasoningFallback
        }
        return ""
    }

    /// Extracts a numeric 0..1 control signal from a response (e.g. JSON `"score": 0.82` or standalone float).
    public static func extractFirstNormalizedScalar(from text: String) -> Double? {
        let pattern = #"(?<!\w)(-?\d+(?:\.\d+)?)(?!\w)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            if let v = Double(ns.substring(with: m.range(at: 1))), v.isFinite {
                if v >= 0 && v <= 1 { return v }
                if v > 1 && v <= 10 { return v / 10.0 }
                if v > 10 && v <= 100 { return v / 100.0 }
            }
        }
        return nil
    }
}

// MARK: - Universal Studio Action Parsing (Phase 12.1 & 12.2)

/// Concrete live actions that a Local AI (`AgentNode`) can perform directly on Krama Studio.
public enum LocalAIStudioAction: Equatable, Sendable {
    /// Execute a safe Krama CLI command (e.g. `node add shape3d`, `set lfo rate 2.5`, `connect a b`, `cue go 2`).
    case command(name: String, tokens: [String], rawLine: String)
    /// Create or live-edit a shader file (`fs` ISF, `glsl`, or `metal`).
    case shader(ext: String, code: String)
    /// Create Moodboard swatches + live RampNode gradient from `#RRGGBB` hex colors.
    case palette(colors: [String])
}

public enum LocalAIActionParser {
    /// Safe Krama commands (verified against live `CommandRegistry`) that a local AI agent may execute directly.
    public static let safeCommands: Set<String> = [
        "node", "edit", "connect", "disconnect", "patch", "unpatch",
        "cue", "timeline", "tempo", "transport", "monitor", "camera",
        "board", "layout", "rename", "rm", "minimize", "focus",
        "pin", "freeze", "bypass", "clock", "group", "ungroup",
        "mix", "history", "lens", "macro", "surface", "deck",
        "undo", "redo", "theme",
    ]

    /// Unified Krama Studio system prompt covering every capability in Krama (shaders, 3D, signals, audio, vision, show control, moodboard).
    public static let unifiedStudioSystemPrompt = """
    You are Krama Studio's embedded Local AI operator. You directly control a live Metal GPU creative-coding studio (2D textures & ISF/GLSL/Metal shaders, 3D Satin PBR scenes, real-time signals/LFOs/math/audio FFT/Vision hand & pose tracking, Timeline/Cue/Clock show control, Moodboard, and live I/O).
    Act directly on the studio whenever the user asks to create, edit, connect, animate, shade, light, or modify anything. Keep prose outside code blocks concise (1-2 sentences) and strictly use the verified Krama command names, port names, shader formats, and parameter schemas below.
    """

    /// System prompt instructions teaching any local LLM ALL of Krama Studio's verified live abilities,
    /// exact `CommandRegistry` commands, all 3 shader formats (.fs, .glsl, .metal), and real node ports/params.
    public static func studioActionSystemAppendix(
        studioSummary: String,
        commandCatalog: String = "",
        wiredTargetSummary: String? = nil,
        wiredShaderName: String? = nil,
        wiredShaderSource: String? = nil,
        wiredShaderError: String? = nil
    ) -> String {
        var text = """

        --- KRAMA STUDIO VERIFIED LIVE ACTIONS & COMPLETE SCHEMA ---
        Emit fenced blocks to act DIRECTLY on the live Krama Studio workspace:

        1. ```krama block (one command per line, NO `$` prefix, NO inline `#` comments):
           - Add node: `krm node add <kind> [name]`
           - Edit any parameter: `krm edit <node> <param> <value>` (NOTE: verb is `edit`, quote values with spaces e.g. `krm edit shape3d shape "Rounded Box"`)
           - Wire ports: `krm connect <from> <to> [input_port]` or `krm connect <from>:<out_port> <to> [input_port]`
           - Disconnect: `krm disconnect <to> [input_port]`
           - Modulate via Bus: `krm patch "<source_addr> -> <node>.<param>"`
             Bus sources: `/sig/<node>/out`, `/audio/<node>/bass` (`sub|bass|mid|high|rms`), `/vision/<node>/pinch` (`hand_x|hand_y|pinch|openness|head_x|head_y|head_yaw|mouth|body_x|body_y|hands_up`), `/time/beat`, `/clock/beat_phase`
           - Show / Transport / Clocks / Layout / Snapshots:
             `krm tempo <bpm>` | `krm transport play|pause|toggle|reset` | `krm cue go <n>` | `krm timeline play|pause|seek <sec>`
             `krm clock source <internal|midi|mtc|ltc|link>` | `krm layout balance` | `krm history save "<name>"` | `krm lens work|patch|board|stage3d`
           - Moodboard: `krm board add-swatch #RRGGBB "Name"` | `krm board add-note "Title" "Body"`

        2. VERIFIED NODE KINDS, PORTS & KEY PARAMETERS (for newly created nodes):
           - 2D / Texture:
             * `noise` (in: phase; out: out[texture], signal[signal]) — params: dimension, algorithm, period[0.001..10], harmonics[1..8], roughness[0..1], spread[1..4], phase, amplitude[0..2], exponent[0.1..10]
             * `blur` (in: in; out: out) — params: radius[0..150], edge_mode[Clamp|Zero]
             * `edge` (in: in; out: out) — params: gain[0..10], threshold[0..1], color[#hex], bg_color[#hex], transparent_bg[bool], overlay[0..1], invert[bool]
             * `ramp` (in: in,phase; out: out,signal) — params: stops, mode, phase
             * Also: `shape2d`, `color`, `outline`, `displace` (in: in,map), `level`, `feedback`, `transform`, `key`, `lut`, `mask` (in: in,mask), `blend` (in: a,b,mask), `mix` (in: layer1..layer8), `switch`, `shader-fs`, `shader-glsl`, `shader-metal`
           - 3D / Spatial:
             * `shape3d` (out: geo[geometry], out[texture]) — params: shape[Box|Rounded Box|Sphere|Plane|Cylinder|Tube|Arc|Cone|Torus|Capsule|Squircle|Polyhedron|Parametric|Supershape], pos_x/y/z, rot_x/y/z, scale_x/y/z, radius, detail, size_w/h/d
             * `mat3d` (out: mat[data], out[texture]) — params: base_color[#hex], metallic[0..1], roughness[0.04..1], specular[0..1], emissive_color[#hex], emissive_strength[0..10], clearcoat[0..1]
             * `light3d` (out: out) — params: type[Directional|Point|Spot], enabled[bool], color[#hex], intensity[0..50], pos_x/y/z, target_x/y/z, cast_shadows[bool]
             * `cam3d` (out: cam[data], out[texture]) — params: mode[Orbit|Free], projection[Perspective|Orthographic], yaw, pitch, distance, turntable[bool], turntable_speed
             * `render3d` (in: geometry[multi], camera[data], material[data]; out: out, depth, normal)
             * Also: `text3d`, `displace3d` (in: geometry,map), `trail3d` (in: target), `raymarch`, `merge3d` (in: geometry[multi]), `clone` (in: geometry), `array3d`, `particles3d`, `pointmat`, `env3d`, `pass3d`, `splat`, `draft`, `stage`, `surface`
           - Control / Signals:
             * `lfo` (out: out) — params: shape[sine|triangle|saw|square], rate[0.01..20], amp[0..1], offset[0..1]
             * Also: `clock`, `time`, `value`, `random`, `sequencer`, `math` (in: a,b), `map`, `counter`, `compare`, `gate`, `sample-hold`, `delay`, `smooth`, `trigger`, `envelope`
           - Audio / Sensors / AI / Data / I/O:
             * `audio-bands` (out: sub,bass,mid,high,energy,beat,onset)
             * `vision` (in: in; out: out,x,y,vx,vy,mag)
             * `vision-pose` (in: in; out: out,hand_x,hand_y,pinch,openness,head_x,head_y,head_yaw,mouth,body_x,body_y,hands_up,confidence) — params: mode[Hand + Face|Hand|Face|Body Pose|All], smoothing[0..0.92], overlay[bool], mirror_x[bool]
             * `mlx` (in: in; out: out,mask,data,signal) — params: mode[Person Matte|Foreground Mask|Attention Saliency|Object Saliency|Upscale 2x|Upscale 4x|VLM Caption], quality[Fast|Balanced|Accurate], background[Transparent|Black|Blur|Chroma Green], invert_mask[bool]
             * `monitor` (polymorphic universal probe: in[any]->out[any]), `agent`, `spread`, `data-table`, `http`, `camera-in`, `syphon-in`, `syphon-out`, `ndi-in`, `ndi-out`, `osc-out`, `midi-out`, `dmx`, `output`, `cue`, `timeline`
           - Common params on ALL visual nodes: `opacity`[0..1], `brightness`[-1..1], `contrast`[0..2], `saturation`[0..2], `hue`[-180..180], `invert`[bool], `tint`[#hex], `fit`[fit|fill|stretch|actual], `rotate`[0|90|180|270], `flip`[bool], `mirror`[bool]

        3. ALL 3 VERIFIED KRAMA SHADER FORMATS (compiled via glslang -> SPIRV-Cross -> Metal):
           CRITICAL RULES FOR ALL SHADERS:
           - NEVER declare helper functions nested inside `main()` or `mainImage()` (GLSL forbids nested functions; put helpers at top level before `main`/`mainImage`).
           - When editing a wired/existing shader, PRESERVE its exact format (`.glsl` stays `/* krama */` + `mainImage`; `.fs` stays ISF `/*{...}*/` + `main`; `.metal` stays `/* krama */` + `float4 krama(...)`).
           - Format A — Krama `.glsl` (Shadertoy style, use ```glsl fence):
             Header uses `/* krama ... */` TOML with `[settings.<name>]` (`type = "number" | "colour" | "bool" | "choice"`, `range = "min...max"`, `default = ...`). Settings become globals automatically (`warm.rgb` for `"colour"`). Built-ins: `iTime`, `iResolution`. Entry point: `void mainImage(out vec4 fragColor, in vec2 fragCoord)` writing `fragColor = vec4(...);`.
             ```glsl
             /* krama
             krama = 1
             about = "Example"

             [settings.scale]
             type = "number"
             range = "1...20"
             default = 6.0

             [settings.glow]
             type = "colour"
             default = "#4DA6FF"
             */
             void mainImage(out vec4 fragColor, in vec2 fragCoord) {
                 vec2 uv = fragCoord / iResolution.xy;
                 float w = 0.5 + 0.5 * sin(uv.x * scale + iTime);
                 fragColor = vec4(glow.rgb * w, 1.0);
             }
             ```
           - Format B — ISF 2.0 `.fs` (use ```isf fence):
             UPPERCASE JSON keys ONLY (`"INPUTS"`, `"NAME"`, `"TYPE"`, `"DEFAULT"`, `"MIN"`, `"MAX"`). Valid `"TYPE"` ONLY: `"float"`, `"bool"`, `"color"`, `"point2D"`, `"long"`, `"image"`, `"audio"`, `"audioFFT"`. For `"color"`, `"DEFAULT"` MUST be 4-float array `[r, g, b, a]` (NEVER `"#hex"`). NEVER re-declare uniforms from `INPUTS`, NEVER name an input `in`/`out`/`time`/`uv`. Sample image inputs with `IMG_NORM_PIXEL(inputImage, uv)`. Built-ins: `isf_FragNormCoord`, `RENDERSIZE`, `TIME`, `FRAMEINDEX`. Entry point: `void main()` writing `gl_FragColor = vec4(...);`.
             ```isf
             /*{
               "INPUTS": [
                 { "NAME": "speed", "TYPE": "float", "DEFAULT": 1.0, "MIN": 0.1, "MAX": 4.0 },
                 { "NAME": "tint", "TYPE": "color", "DEFAULT": [0.1, 0.8, 1.0, 1.0] }
               ]
             }*/
             void main() {
                 vec2 uv = isf_FragNormCoord;
                 float v = 0.5 + 0.5 * sin(uv.x * 12.0 + TIME * speed);
                 gl_FragColor = vec4(tint.rgb * v, 1.0);
             }
             ```
           - Format C — Krama `.metal` (use ```metal fence):
             Uses `/* krama ... */` header and entry point `float4 krama(float2 uv, KramaInfo k, KramaSettings s)` accessing `k.time` and `s.<setting>` (e.g. `s.scale`, `s.glow.rgb`), returning `float4(col, 1.0)`.

        4. Live Color Palette: emit a ```palette block with `#RRGGBB` hex codes (creates Moodboard swatches + live Ramp gradient).
        """
        if let target = wiredTargetSummary, !target.isEmpty {
            text += """


            PRIMARY WIRED TARGET NODE (connected directly into this AI node):
            \(target)
            IMPORTANT: Unless the user explicitly names a different node, treat implicit requests ("make it red", "faster", "add blur", "modulate it", "connect an LFO", "turn it into a torus", etc.) as targeting this wired node directly!
            """
        }
        if !commandCatalog.isEmpty {
            text += "\n\nLIVE KRAMA SAFE COMMANDS (exact registered names & parameters):\n\(commandCatalog)"
        }
        if !studioSummary.isEmpty {
            text += "\n\nCURRENT LIVE STUDIO GRAPH (exact node names, ports, current values & allowed parameter ranges/choices):\n\(studioSummary)"
        }
        if let sName = wiredShaderName, let sSrc = wiredShaderSource {
            text += "\n\nTARGET SHADER (`\(sName)`) — returning a complete shader block in the SAME format will live-edit & hot-reload this shader:\n```\n\(sSrc.prefix(3500))\n```"
            if let err = wiredShaderError, !err.isEmpty {
                text += "\nCURRENT COMPILE ERROR:\n\(err)"
            }
        }
        return text
    }

    /// Extracts executable Studio Actions (commands, shaders, palettes) from a local AI response.
    public static func parseActions(from response: String) -> [LocalAIStudioAction] {
        var actions: [LocalAIStudioAction] = []
        let lines = response.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var inFence = false
        var fenceLang = ""
        var fenceLines: [String] = []
        var parsedFromFences = false

        func flushFence() {
            let lang = fenceLang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let content = fenceLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return }

            switch lang {
            case "krama", "krm", "commands", "cmd", "sh", "bash", "zsh":
                for raw in fenceLines {
                    if let cmd = parseCommandLine(raw) {
                        actions.append(cmd)
                        parsedFromFences = true
                    }
                }
            case "isf", "fs":
                if looksLikeCompleteShader(content) {
                    actions.append(.shader(ext: "fs", code: content))
                    parsedFromFences = true
                }
            case "glsl", "frag":
                if looksLikeCompleteShader(content) {
                    let ext = content.contains("/*{") ? "fs" : "glsl"
                    actions.append(.shader(ext: ext, code: content))
                    parsedFromFences = true
                }
            case "metal", "msl":
                if looksLikeCompleteShader(content) {
                    actions.append(.shader(ext: "metal", code: content))
                    parsedFromFences = true
                }
            case "palette", "colors", "hex":
                let hexes = extractHexColors(from: content)
                if !hexes.isEmpty {
                    actions.append(.palette(colors: hexes))
                    parsedFromFences = true
                }
            case "":
                // Untyped code fence: check if it contains krm lines or a full shader.
                var foundCmd = false
                for raw in fenceLines {
                    if let cmd = parseCommandLine(raw) {
                        actions.append(cmd)
                        foundCmd = true
                        parsedFromFences = true
                    }
                }
                if !foundCmd && looksLikeCompleteShader(content) {
                    let ext = (content.contains("metal_stdlib") || content.contains("float4 krama("))
                        ? "metal"
                        : (content.contains("/*{") ? "fs" : "glsl")
                    actions.append(.shader(ext: ext, code: content))
                    parsedFromFences = true
                }
            default:
                break
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inFence {
                    flushFence()
                    inFence = false
                    fenceLang = ""
                    fenceLines = []
                } else {
                    inFence = true
                    fenceLang = String(trimmed.dropFirst(3)).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                    fenceLines = []
                }
            } else if inFence {
                fenceLines.append(line)
            }
        }
        if inFence { flushFence() }

        // Fallback: if model wrote bare `krm ...` lines without markdown fences, pick them up cleanly.
        if !parsedFromFences {
            for line in lines {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("krm ") || t.hasPrefix("- krm ") || t.hasPrefix("`krm ") {
                    let cleaned = t.replacingOccurrences(of: "`", with: "")
                        .replacingOccurrences(of: "- krm ", with: "krm ")
                    if let cmd = parseCommandLine(cleaned) {
                        actions.append(cmd)
                    }
                }
            }
        }

        return actions
    }

    public static func looksLikeCompleteShader(_ code: String) -> Bool {
        let hasMain = code.contains("void main")
            || code.contains("float4 krama(")
            || code.contains("fragment ")
            || code.contains("kernel void")
        let hasOutput = code.contains("gl_FragColor")
            || code.contains("fragColor")
            || code.contains("return ")
            || code.contains("outColor")
        return hasMain && hasOutput && code.count >= 40
    }

    public static func extractHexColors(from text: String) -> [String] {
        let pattern = #"#[0-9A-Fa-f]{6}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var out: [String] = []
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let hex = ns.substring(with: m.range).uppercased()
            if !out.contains(hex) { out.append(hex) }
        }
        return out
    }

    public static func parseCommandLine(_ rawLine: String) -> LocalAIStudioAction? {
        var s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("#"), !s.hasPrefix("//") else { return nil }
        if s.hasPrefix("$ ") { s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        var tokens = tokenizeShellWords(s)
        guard !tokens.isEmpty else { return nil }
        if tokens[0].lowercased() == "krm" { tokens.removeFirst() }
        guard var verb = tokens.first?.lowercased() else { return nil }
        var args = Array(tokens.dropFirst())
        // Normalize common LLM command aliases to Krama's exact registered CommandRegistry verbs.
        if verb == "set" { verb = "edit" }
        else if verb == "snapshot" { verb = "history"; args = ["save"] + args }
        guard safeCommands.contains(verb) else { return nil }
        return .command(name: verb, tokens: args, rawLine: ([verb] + args).joined(separator: " "))
    }

    public static func tokenizeShellWords(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var escape = false
        for ch in input {
            if escape {
                current.append(ch)
                escape = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escape = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil }
                else { current.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
