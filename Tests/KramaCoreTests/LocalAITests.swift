import Testing
@testable import KramaCore

@Test func localAIURLNormalizationAndVisionDetection() {
    #expect(LocalAIClient.normalizedBaseURL("auto") == "http://127.0.0.1:8000/v1")
    #expect(LocalAIClient.normalizedBaseURL("http://127.0.0.1:8080") == "http://127.0.0.1:8080/v1")
    #expect(LocalAIClient.normalizedBaseURL("127.0.0.1:11434/") == "http://127.0.0.1:11434/v1")
    #expect(LocalAIClient.normalizedBaseURL("http://localhost:1234/v1/") == "http://localhost:1234/v1")

    #expect(LocalAIClient.looksLikeVisionModel("mlx-community/Qwen3-VL-8B-Instruct-4bit"))
    #expect(LocalAIClient.looksLikeVisionModel("mlx-community/Qwen2.5-VL-3B-Instruct-4bit"))
    #expect(!LocalAIClient.looksLikeVisionModel("mlx-community/Qwen3.8-27B-4bit"))
}

@Test func localAIStripsThinkingTagsAndExtractsNormalizedScalar() {
    let raw = "<think>let me analyze the lighting carefully</think>Energy score: 0.78 — punchy neon contrast."
    let stripped = LocalAIClient.stripThinkingTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(!stripped.contains("<think>"))
    #expect(stripped.hasPrefix("Energy score: 0.78"))
    #expect(LocalAIClient.extractFirstNormalizedScalar(from: stripped) == 0.78)
    #expect(LocalAIClient.extractFirstNormalizedScalar(from: "Intensity is 85%") == 0.85)
    #expect(LocalAIClient.extractFirstNormalizedScalar(from: "Rating: 7.5/10") == 0.75)

    // Fallback when a thinking model burns max_tokens inside reasoning_content
    let fallback = LocalAIClient.extractCleanResponse(content: "", reasoningFallback: "Add bloom pass with intensity 0.6")
    #expect(fallback.contains("Add bloom pass"))
    #expect(LocalAIClient.looksLikeEmbeddingModel("bge-m3-mlx-8bit"))
    #expect(!LocalAIClient.looksLikeEmbeddingModel("Qwen3.8-27B-MLX-4bit"))
}

@Test func localAIRoleProfilesAndMoodboardStyleContext() {
    #expect(LocalAIRoleProfile.builtIn.count >= 5)
    #expect(LocalAIRoleProfile.named("shader-copilot").name == "Shader Co-Pilot")
    #expect(LocalAIRoleProfile.named("Vision Critic").id == "vision-critic")

    var board = MoodboardState()
    let n1 = board.addNote(title: "Lighting Ref", text: "Warm tungsten rim with cool teal shadows")
    _ = board.addSwatch(hex: "#FF6A2B", title: "Rim")
    let ctx = LocalAIStyleContext.fromMoodboard(board, selectedIDs: [n1.id])
    #expect(ctx.itemCount == 1)
    #expect(ctx.summaryText.contains("Warm tungsten rim"))

    let allCtx = LocalAIStyleContext.fromMoodboard(board)
    #expect(allCtx.itemCount == 2)
    #expect(allCtx.paletteHexes.contains("#FF6A2B"))
}

@Test func localAIConfigRoundTripAndCategories() throws {
    #expect(Theme.PatchbayNodeCategory.ai.menuKinds.contains("mlx"))
    #expect(Theme.PatchbayNodeCategory.ai.menuKinds.contains("agent"))
    #expect(Theme.PatchbayNodeCategory.sensors.menuKinds.contains("vision-pose"))
    #expect(Theme.PatchbayNodeCategory.category(forKind: "mlx") == .ai)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "agent") == .ai)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "vision-pose") == .sensors)

    var cfg = KramaConfig()
    cfg.localAIEndpoint = "http://127.0.0.1:8000/v1"
    cfg.localAIAPIKey = "test-omlx-key"
    cfg.localAIModel = "mlx-community/Qwen3-VL-8B-Instruct-4bit"
    cfg.localAIMaxTokens = 512
    let toml = cfg.tomlText
    let parsed = try KramaConfig(toml: toml)
    #expect(parsed.localAIEndpoint == "http://127.0.0.1:8000/v1")
    #expect(parsed.localAIAPIKey == "test-omlx-key")
    #expect(parsed.localAIModel == "mlx-community/Qwen3-VL-8B-Instruct-4bit")
    #expect(parsed.localAIMaxTokens == 512)
}

@Test func localAIActionParserExtractsSafeCommandsShadersAndPalettes() {
    let reply = """
    Here's a pulsing 3D & shader setup:
    ```krama
    krm node add shape3d torus
    krm set torus shape "Torus"
    krm connect torus render3d
    krm quit
    ```
    ```isf
    /*{ "INPUTS": [] }*/
    void main() {
        gl_FragColor = vec4(isf_FragNormCoord, 0.5 + 0.5 * sin(TIME), 1.0);
    }
    ```
    ```palette
    #FF3B5C #16F2B3 #2B2D42
    ```
    """
    let actions = LocalAIActionParser.parseActions(from: reply)
    // Unsafe `quit` must be filtered out; 3 safe commands + 1 ISF shader + 1 palette remain.
    #expect(actions.count == 5)
    if case .command(let name, let tokens, _) = actions[0] {
        #expect(name == "node")
        #expect(tokens == ["add", "shape3d", "torus"])
    } else { Issue.record("Expected node command") }
    if case .command(let name, let tokens, _) = actions[1] {
        // `set` alias normalizes to Krama's registered `edit` verb
        #expect(name == "edit")
        #expect(tokens == ["torus", "shape", "Torus"])
    } else { Issue.record("Expected edit command") }
    if case .shader(let ext, let code) = actions[3] {
        #expect(ext == "fs")
        #expect(code.contains("gl_FragColor"))
    } else { Issue.record("Expected ISF shader") }
    if case .palette(let colors) = actions[4] {
        #expect(colors == ["#FF3B5C", "#16F2B3", "#2B2D42"])
    } else { Issue.record("Expected palette") }

    // Shadertoy-style Krama .glsl (using fragColor with NO return) and Krama .metal (float4 krama) must both parse!
    let glslReply = """
    ```glsl
    /* krama
    krama = 1
    */
    void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        vec2 uv = fragCoord / iResolution.xy;
        fragColor = vec4(uv, 0.5, 1.0);
    }
    ```
    """
    let glslActions = LocalAIActionParser.parseActions(from: glslReply)
    #expect(glslActions.count == 1)
    if case .shader(let ext, let code) = glslActions[0] {
        #expect(ext == "glsl")
        #expect(code.contains("fragColor"))
    } else { Issue.record("Expected GLSL mainImage shader") }

    let metalReply = """
    ```metal
    /* krama
    kind = "shader"
    */
    float4 krama(float2 uv, KramaInfo k, KramaSettings s) {
        return float4(uv, 0.5, 1.0);
    }
    ```
    """
    let metalActions = LocalAIActionParser.parseActions(from: metalReply)
    #expect(metalActions.count == 1)
    if case .shader(let ext, let code) = metalActions[0] {
        #expect(ext == "metal")
        #expect(code.contains("float4 krama("))
    } else { Issue.record("Expected Krama Metal shader") }
}

@Test func moodboardNotesAutoSizeAndResizeWithinBounds() {
    var board = MoodboardState()
    let longText = String(repeating: "Shader tweak line\n", count: 12)
    let note = board.addNote(title: "AI Notes", text: longText)
    #expect(note.width >= 320 && note.height >= 210)

    let ok1 = board.resizeItem(id: note.id, width: 520, height: 410)
    #expect(ok1)
    #expect(board.items.first?.width == 520 && board.items.first?.height == 410)

    // Clamps to sensible minimum & maximum bounds
    let ok2 = board.resizeItem(id: note.id, width: 20, height: 10)
    #expect(ok2)
    #expect(board.items.first?.width == 120 && board.items.first?.height == 80)
}

@Test func localAIResolvesHuggingFaceRepoNameToLoadedOMLXModelID() {
    let loaded = [
        LocalAIModelInfo(id: "bge-m3-mlx-8bit", displayName: "bge-m3-mlx-8bit", source: "server", isVision: false, isMLX: true),
        LocalAIModelInfo(id: "Qwen3.8-27B-MLX-4bit", displayName: "Qwen3.8-27B-MLX-4bit", source: "server", isVision: false, isMLX: true),
    ]
    #expect(LocalAIClient.resolveModelID(preferred: "auto", loadedModels: loaded, preferVision: false) == "Qwen3.8-27B-MLX-4bit")
    #expect(LocalAIClient.resolveModelID(preferred: "mlx-community/Qwen3.8-27B-4bit", loadedModels: loaded, preferVision: false) == "Qwen3.8-27B-MLX-4bit")
    #expect(LocalAIClient.resolveModelID(preferred: "lmstudio-community/Qwen3.8-27B-MLX-4bit", loadedModels: loaded, preferVision: false) == "Qwen3.8-27B-MLX-4bit")
}
