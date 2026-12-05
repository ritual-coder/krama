import Foundation
import Testing
@testable import KramaCore

@Test func configReadsTheTerminalBlock() throws {
    let config = try KramaConfig(toml: """
        # my settings
        [terminal]
        font_family = "JetBrains Mono"   # trailing comment
        font_size = 15
        background = "#102030"
        future_setting = true
        """)
    #expect(config.terminal.fontFamily == "JetBrains Mono")
    #expect(config.terminal.fontSize == 15)
    #expect(config.terminal.background == RGBColor(hex: "102030"))
    #expect(config.terminal.foreground == KramaConfig().terminal.foreground)  // not in the file: default
}

@Test func emptyConfigIsAllDefaults() throws {
    #expect(try KramaConfig(toml: "") == KramaConfig())
    #expect(try KramaConfig(toml: "[other]\nx = 1\n") == KramaConfig())
}

@Test func badConfigIsReportedNotIgnored() {
    #expect(throws: ConfigError(line: 2, message: "expected key = value")) { try KramaConfig(toml: "[terminal]\nfont_size 15") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[terminal]\nfont_size = \"big\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[terminal]\nfont_size = 500") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[terminal]\nbackground = \"blue\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[terminal") }
}

@Test func hashInsideAStringIsNotAComment() throws {
    let table = try TOMLSubset.parse("c = \"#FF0000\" # red")
    #expect(table[""]?["c"] == .string("#FF0000"))
}

@Test func dropActionDefaultsToTypingThePath() throws {
    #expect(KramaConfig().dropAction == .path)
    #expect(try KramaConfig(toml: "[drop]\naction = \"preview\"").dropAction == .preview)
    #expect(try KramaConfig(toml: "[drop]\naction = \"path\"\n[terminal]\nfont_size = 15").terminal.fontSize == 15)
    #expect(throws: ConfigError(line: 0, message: "drop.action must be \"path\" or \"preview\"")) {
        try KramaConfig(toml: "[drop]\naction = \"open\"")
    }
}

@Test func templateDescribesTheDefaults() throws {
    #expect(try KramaConfig(toml: KramaConfig.template) == KramaConfig())
    // Saved for inspection and for setting up a real config by hand.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    try KramaConfig.template.write(to: root.appendingPathComponent(".build/config-template.toml"), atomically: true, encoding: .utf8)
}

@Test func settingsSurviveBeingWrittenAndReadBack() throws {
    var c = KramaConfig()
    c.terminal.fontFamily = "Monaco"
    c.terminal.fontSize = 18
    c.terminal.background = RGBColor(hex: "#301020")!
    c.terminal.selection = RGBColor(r: 1, g: 0.5, b: 0)
    c.dropAction = .preview
    let back = try KramaConfig(toml: c.tomlText)
    #expect(back.terminal.fontFamily == "Monaco" && back.terminal.fontSize == 18 && back.dropAction == .preview)
    #expect(back.terminal.background.hex == "#301020" && back.terminal.selection.hex == "#FF8000")
    #expect(try KramaConfig(toml: KramaConfig(toml: c.tomlText).tomlText) == back)  // stable after one round
}

@Test func themesSetTheColoursAndAreRemembered() throws {
    let retro = KramaConfig().withTheme(.retro, darkMode: true)
    #expect(retro.theme == .retro && retro.terminal.foreground.hex == "#33FF66" && retro.terminal.background.hex == "#050A05")
    #expect(retro.terminal.fontSize == KramaConfig().terminal.fontSize)            // a theme does not touch the font
    #expect(KramaConfig().withTheme(.system, darkMode: true).terminal.background == KramaConfig().withTheme(.dark, darkMode: true).terminal.background)
    #expect(KramaConfig().withTheme(.system, darkMode: false).terminal.background == KramaConfig().withTheme(.light, darkMode: false).terminal.background)
    #expect(retro.withTheme(.custom, darkMode: true).terminal == retro.terminal)   // custom keeps the colours
    #expect(KramaConfig().theme == .krama && KramaConfig().withTheme(.krama, darkMode: true) == KramaConfig())  // defaults are the Krama theme
    #expect(KramaConfig().terminal.background.hex == "#090907" && KramaConfig().terminal.selection.hex == "#FB083E")
    #expect(try KramaConfig(toml: retro.tomlText) == retro)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[theme]\nname = \"neon\"") }
    #expect(Set(Theme.choices.map(\.title)) == ["Krama", "System", "Dark", "Light", "Minimal", "Y2K", "Retro"])
}

@Test func chromeColoursFollowTheBackground() {
    for theme in Theme.choices where theme != .system {
        let c = theme.colors(darkMode: true)!
        #expect(c.background.isDark == (theme != .light), "\(theme.title)")
    }
    let line = RGBColor(hex: "#000000")!.mixed(with: RGBColor(hex: "#FFFFFF")!, 0.25)
    #expect(line.hex == "#404040")
}

@Test func resizableSplitsAreOnByDefaultAndSaved() throws {
    #expect(KramaConfig().resizableSplits == true)
    var c = KramaConfig(); c.resizableSplits = false
    #expect(try KramaConfig(toml: c.tomlText).resizableSplits == false)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[panes]\nresizable = \"yes\"") }
}

@Test func studioLayoutIsOnByDefaultAndSaved() throws {
    #expect(KramaConfig().studioLayout)
    var c = KramaConfig(); c.studioLayout = false
    #expect(try KramaConfig(toml: c.tomlText).studioLayout == false)
    #expect(try KramaConfig(toml: "[panes]\nresizable = true").studioLayout)  // an older file without the line
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[panes]\nstudio_layout = 1") }
}

@Test func codeOverShaderIsOffByDefaultAndSaved() throws {
    #expect(KramaConfig().codeOverShader == false)
    var c = KramaConfig(); c.codeOverShader = true
    #expect(try KramaConfig(toml: c.tomlText).codeOverShader)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[code]\nover_shader = \"yes\"") }
}

@Test func liveEventsAreOffByDefaultAndSaved() throws {
    #expect(KramaConfig().agentEvents == false)
    var c = KramaConfig(); c.agentEvents = true
    #expect(try KramaConfig(toml: c.tomlText).agentEvents)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[agents]\nevents = 1") }
}

@Test func autoSaveAndAllowExternalDefaultsAndSerialization() throws {
    #expect(KramaConfig().codeAutoSave == false)
    #expect(KramaConfig().agentsAllowExternal == true)
    var c = KramaConfig()
    c.codeAutoSave = true
    c.agentsAllowExternal = false
    let parsed = try KramaConfig(toml: c.tomlText)
    #expect(parsed.codeAutoSave == true)
    #expect(parsed.agentsAllowExternal == false)
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[code]\nauto_save = \"yes\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[agents]\nallow_external = 0") }
}

@Test func batchDNewSettingsDefaultsRoundTripAndValidation() throws {
    let d = KramaConfig()
    #expect(d.paneStyle == .header)
    #expect(d.nodeColorMode == .full)
    #expect(d.hoverChromeOnly == false)
    #expect(d.searchDefaultGrid == false)
    #expect(d.historyLimit == 500)
    #expect(d.codeOverShaderDim == 0.35)
    #expect(d.codeCompileDelay == 0.5)
    #expect(d.codeDefaultFormat == "fs")
    #expect(d.agentsDefault == "claude")
    #expect(d.agentsAutoSnapshot == true)
    #expect(d.gamepadDeadzone == 0.05)
    #expect(d.defaultBPM == 120.0)
    #expect(d.audioSmoothing == 0.0)
    #expect(d.mutePreviewsByDefault == false)
    #expect(d.targetFPS == 60)
    #expect(d.renderScale == 1.0)
    #expect(d.screenshotMax == 1280)
    #expect(d.syphonServerPrefix == "Krama")
    #expect(d.syphonAutoPublish == false)
    #expect(d.ndiRuntimePath == "")
    #expect(d.captureFPS == 60)
    #expect(d.captureShowCursor == false)
    #expect(ParamSpec.drawingDefaults["publish_syphon"] == .bool(false))

    var c = KramaConfig()
    c.paneStyle = .pills
    c.nodeColorMode = .dots
    c.hoverChromeOnly = true
    c.searchDefaultGrid = true
    c.historyLimit = 120
    c.codeOverShaderDim = 0.65
    c.codeCompileDelay = 1.25
    c.codeDefaultFormat = "metal"
    c.agentsDefault = "gemini"
    c.agentsAutoSnapshot = false
    c.gamepadDeadzone = 0.15
    c.defaultBPM = 132.5
    c.audioSmoothing = 0.45
    c.mutePreviewsByDefault = true
    c.targetFPS = 120
    c.renderScale = 0.5
    c.screenshotMax = 640
    c.syphonServerPrefix = "Stage"
    c.syphonAutoPublish = true
    c.ndiRuntimePath = "/opt/homebrew/lib/libndi.dylib"
    c.captureFPS = 30
    c.captureShowCursor = true

    let parsed = try KramaConfig(toml: c.tomlText)
    #expect(parsed == c)

    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[code]\ncompile_delay = 5.0") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[code]\nover_shader_dim = 0.95") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[code]\ndefault_format = \"hlsl\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[gamepad]\ndeadzone = 0.8") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[agents]\ndefault_agent = \"unknown\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[audio]\ndefault_bpm = 10") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[audio]\nsmoothing = 0.99") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[performance]\ntarget_fps = 5") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[performance]\nrender_scale = 2.0") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[history]\nlimit = 2") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[capture]\nfps = 2") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[panes]\nstyle = \"floating\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[theme]\nnode_colors = \"neon\"") }
}

@Test func multiSurfaceThemePalettesHaveDistinctDepthAndSemanticCategories() {
    for theme in Theme.choices {
        let dark = theme != .light
        let cfg = KramaConfig().withTheme(theme, darkMode: dark)
        let pal = theme.palette(terminal: cfg.terminal, darkMode: dark)
        #expect(pal.chassis != pal.panel, "\(theme.title) chassis vs panel")
        #expect(pal.panel != pal.raised, "\(theme.title) panel vs raised")
        #expect(pal.accent != pal.secondaryAccent, "\(theme.title) dual accents")
        #expect(pal.categoryColor(for: "shader") == pal.catShader)
        #expect(pal.categoryColor(for: "video") == pal.catVideo)
        #expect(pal.categoryColor(for: "image") == pal.catImage)
        #expect(pal.categoryColor(for: "audio") == pal.catAudio)
        #expect(pal.categoryColor(for: "text") == pal.catDocument)
        #expect(pal.categoryColor(for: "syphon-out") == pal.catLiveIO)
        let categories: [String] = [
            pal.catShader.hex, pal.catVideo.hex, pal.catImage.hex, pal.catAudio.hex,
            pal.catLiveIO.hex, pal.catTerminal.hex, pal.catCode.hex, pal.catDocument.hex,
        ]
        #expect(Set(categories).count == 8, "\(theme.title) must give each node category a distinct colour: \(categories)")
        #expect(!categories.contains(pal.accent.hex), "\(theme.title) accent must not match any node category")
        #expect(!categories.contains(pal.secondaryAccent.hex), "\(theme.title) secondaryAccent must not match any node category")

        let nineCategories = Theme.PatchbayNodeCategory.allCases.map { pal.patchbayCategoryColor(for: $0).hex }
        #expect(Set(nineCategories).count == 9, "\(theme.title) must give each of the 9 Patchbay categories a distinct colour: \(nineCategories)")
        #expect(!nineCategories.contains(pal.accent.hex), "\(theme.title) accent must not match any of the 9 Patchbay categories")
        #expect(!nineCategories.contains(pal.secondaryAccent.hex), "\(theme.title) secondaryAccent must not match any of the 9 Patchbay categories")
        #expect(pal.patchbayCategoryColor(forKind: "vision") == pal.patchbayCategoryColor(for: .sensors))
        #expect(pal.patchbayCategoryColor(forKind: "pd") == pal.patchbayCategoryColor(for: .audio))
        #expect(pal.patchbayCategoryColor(forKind: "mix") == pal.patchbayCategoryColor(for: .composite))
        #expect(pal.patchbayCategoryColor(forKind: "cue") == pal.patchbayCategoryColor(for: .composite))
        #expect(pal.patchbayCategoryColor(forKind: "surface") == pal.patchbayCategoryColor(for: .spatial))
        #expect(pal.patchbayCategoryColor(forKind: "output") == pal.patchbayCategoryColor(for: .io))
        #expect(pal.patchbayCategoryColor(forKind: "shader-fs") == pal.patchbayCategoryColor(for: .texture))
        #expect(pal.patchbayCategoryColor(forKind: "noise") == pal.patchbayCategoryColor(for: .texture))
        #expect(pal.patchbayCategoryColor(forKind: "ramp") == pal.patchbayCategoryColor(for: .texture))
        #expect(pal.patchbayCategoryColor(forKind: "lfo") == pal.patchbayCategoryColor(for: .control))
        #expect(pal.patchbayCategoryColor(forKind: "spread") == pal.patchbayCategoryColor(for: .data))
    }
}

@Test func showDeckOutputAndMappingSettingsRoundTripAndValidation() throws {
    let d = KramaConfig()
    #expect(d.deckLayers == 3)
    #expect(d.deckColumns == 4)
    #expect(d.deckDefaultQuantize == "free")
    #expect(d.deckDefaultAutopilot == "off")
    #expect(d.mixDefaultLayers == 4)
    #expect(d.mixCrossfaderCurve == "linear")

    let pipePlan = try PipeParser.parse("noise:simplex --period=0.5 |> ramp:radial --extend=repeat |> output:0")
    #expect(pipePlan.stages.count == 3)
    #expect(pipePlan.stages[0].kind == .noise)
    #expect(pipePlan.stages[0].target == "simplex")
    #expect(pipePlan.stages[1].kind == .ramp)
    #expect(pipePlan.stages[1].target == "radial")
    #expect(pipePlan.stages[1].flags["extend"] == "repeat")
    #expect(pipePlan.stages[2].kind == .output)
    #expect(d.cueDefaultFade == 1.0)
    #expect(d.cueSpaceTrigger == "deck")
    #expect(d.cueConfirmDelete == true)
    #expect(d.controlSurfaceDefaultScope == "auto")
    #expect(d.showModeConfirmUnlock == true)
    #expect(d.outputDefaultTarget == "window")
    #expect(d.outputDisplayMode == "borderless")
    #expect(d.recordCodec == "prores")
    #expect(d.recordFPS == 0)
    #expect(d.recordSource == "canvas")
    #expect(d.surfaceDefaultAspect == "native")
    #expect(d.surfaceMeshResolution == 3)
    #expect(d.surfaceEdgeBlendGamma == 2.2)
    #expect(d.surfaceMeshSubdivisions == 16)
    #expect(d.defaultMediaFit == "contain")
    #expect(d.videoLoopByDefault == true)
    #expect(d.audioGain == 1.0)
    #expect(d.pauseMinimizedPreviews == false)

    var c = KramaConfig()
    c.confirmCloseLastPane = true
    c.defaultMediaFit = "fill"
    c.videoLoopByDefault = false
    c.reopenLastWorkspace = true
    c.audioGain = 1.75
    c.pauseMinimizedPreviews = true
    c.deckLayers = 6
    c.deckColumns = 8
    c.deckDefaultQuantize = "bar1"
    c.deckDefaultAutopilot = "random"
    c.deckDefaultBeatSync = true
    c.deckBlindPreview = true
    c.mixDefaultLayers = 6
    c.mixDefaultBlend = "screen"
    c.mixCrossfaderCurve = "equal_power"
    c.cueDefaultFade = 2.5
    c.cueSpaceTrigger = "always"
    c.cueConfirmDelete = false
    c.controlSurfaceDefaultScope = "pinned"
    c.controlSurfaceRememberWorkspace = false
    c.showModeConfirmUnlock = false
    c.showModeWatchdogRecover = false
    c.showModeWatchdogSeconds = 12.5
    c.outputDefaultTarget = "2"
    c.outputDisplayMode = "windowed"
    c.outputTestPattern = true
    c.outputPauseUpstreamOnBlackout = true
    c.recordFolder = "/tmp/krama-recordings"
    c.recordCodec = "prores4444"
    c.recordFPS = 30
    c.recordSource = "program"
    c.surfaceDefaultAspect = AspectTarget.r16x9.rawValue
    c.surfaceMeshResolution = 6
    c.surfaceEdgeBlendGamma = 1.8
    c.surfaceCalibrationGrid = false
    c.surfaceMeshSubdivisions = 32
    c.surfaceSnapHandles = true

    let parsed = try KramaConfig(toml: c.tomlText)
    #expect(parsed == c)

    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[deck]\nlayers = 20") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[deck]\nquantize = \"invalid\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[mix]\ncrossfader_curve = \"log\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[cue]\nspace_trigger = \"never\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[recording]\nfps = 45") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[recording]\ncodec = \"vp9\"") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[mapping]\nmesh_subdivisions = 64") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[mapping]\nmesh_resolution = 10") }
    #expect(throws: ConfigError.self) { try KramaConfig(toml: "[audio]\ninput_gain = 10.0") }
}
