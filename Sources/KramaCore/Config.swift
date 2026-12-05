import Foundation

public struct ConfigError: Error, Equatable, CustomStringConvertible {
    /// 1-based line of a syntax error; 0 when the problem is a value, which names its key.
    public var line: Int
    public var message: String
    public var description: String { line > 0 ? "line \(line): \(message)" : message }
}

public struct RGBColor: Sendable, Equatable {
    public var r: Double, g: Double, b: Double, a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    /// True for colours that need light text and dark window chrome (relative luminance < 0.5).
    public var isDark: Bool { 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.5 }

    /// `amount` of the way from this colour to `other` (0 = this, 1 = other).
    public func mixed(with other: RGBColor, _ amount: Double) -> RGBColor {
        RGBColor(
            r: r + (other.r - r) * amount,
            g: g + (other.g - g) * amount,
            b: b + (other.b - b) * amount,
            a: a + (other.a - a) * amount
        )
    }

    /// "#RRGGBB" when opaque (`a == 1`), or "#RRGGBBAA" when translucent/transparent.
    public var hex: String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        let ab = byte(a)
        if ab >= 255 {
            return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
        }
        return String(format: "#%02X%02X%02X%02X", byte(r), byte(g), byte(b), ab)
    }

    /// Always "#RRGGBBAA", rounded to 8 bits per channel.
    public var hexRGBA: String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X%02X", byte(r), byte(g), byte(b), byte(a))
    }

    /// Parses "#RRGGBB" (alpha = 1) or "#RRGGBBAA" (the leading # is optional).
    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        if digits.count == 6, let value = UInt32(digits, radix: 16) {
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
            a = 1.0
        } else if digits.count == 8, let value = UInt32(digits, radix: 16) {
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
            a = Double(value & 0xFF) / 255
        } else {
            return nil
        }
    }
}

/// Parses the part of TOML that `config.toml` uses: `[section]` headers, `key = value`
/// lines with string, number or boolean values, and `#` comments.
///
/// shortcut: no arrays, inline tables, multi-line strings, dotted keys or string escapes.
/// Replace with a full TOML library when `.studio.toml` workspaces arrive (Phase 8).
public enum TOMLSubset {
    public enum Value: Sendable, Equatable {
        case string(String), number(Double), bool(Bool)
    }

    /// Section name to its keys. Keys before any header are under "".
    public static func parse(_ text: String) throws -> [String: [String: Value]] {
        var result: [String: [String: Value]] = [:]
        var section = ""
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for (index, rawLine) in normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let number = index + 1
            let line = stripComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), line.count > 2 else { throw ConfigError(line: number, message: "bad section header") }
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { throw ConfigError(line: number, message: "expected key = value") }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let raw = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !raw.isEmpty else { throw ConfigError(line: number, message: "expected key = value") }

            let value: Value
            if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
                value = .string(String(raw.dropFirst().dropLast()))
            } else if raw == "true" || raw == "false" {
                value = .bool(raw == "true")
            } else if let n = Double(raw) {
                value = .number(n)
            } else {
                throw ConfigError(line: number, message: "cannot read value \(raw)")
            }
            result[section, default: [:]][key] = value
        }
        return result
    }

    /// Section names in the order they appear, with their 1-based lines (`parse` loses the
    /// order). Call after `parse` succeeded, so headers are known to be well formed.
    public static func sections(_ text: String) -> [(name: String, line: Int)] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { index, raw in
            let line = stripComment(String(raw)).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
            return (String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces), index + 1)
        }
    }

    /// Drop a `#` comment, unless the `#` is inside a quoted string (as in "#FF0000").
    private static func stripComment(_ line: String) -> String {
        var inString = false
        for (i, ch) in zip(line.indices, line) {
            if ch == "\"" { inString.toggle() }
            if ch == "#" && !inString { return String(line[..<i]) }
        }
        return line
    }
}

/// Everything `config.toml` can set. Unknown keys are ignored so that an older Krama can
/// read a newer file.
public struct KramaConfig: Sendable, Equatable {
    public struct Terminal: Sendable, Equatable {
        public var fontFamily = "Menlo"
        public var fontSize = 13.0
        public var foreground = RGBColor(hex: "#F3F2EC")!
        public var background = RGBColor(hex: "#090907")!
        public var selection = RGBColor(hex: "#FB083E")!
    }
    public var terminal = Terminal()

    /// What dropping a file on Krama does. Holding Option while dropping does the other one.
    public enum DropAction: String, Sendable, Equatable {
        /// Type the file's path into the terminal, quoted, without pressing Enter.
        case path
        /// Open images, video and audio as previews (other files still get their path typed).
        case preview
    }
    public var dropAction = DropAction.path

    /// The theme last chosen. Choosing one sets the three colours; changing a colour by hand
    /// afterwards makes it `custom`. `system` follows macOS light or dark mode while running.
    public var theme = Theme.krama

    /// How semantic node category colours appear across the workspace (`full` = 2B studio
    /// coding across headers, borders and sliders; `dots` = 2A subtle category dots only).
    public enum NodeColorMode: String, Sendable, CaseIterable, Equatable {
        case full, dots

        public var title: String {
            switch self {
            case .full: return "Full Studio"
            case .dots: return "Subtle Dots"
            }
        }
    }
    public var nodeColorMode = NodeColorMode.full

    /// How tiled panes on the canvas are framed (`header` = 3A 22pt technical header bar;
    /// `pills` = 3B full-bleed recessed tiles with floating dark-glass pill tags).
    public enum PaneChromeStyle: String, Sendable, CaseIterable, Equatable {
        case header, pills

        public var title: String {
            switch self {
            case .header: return "Header Bars"
            case .pills: return "Floating Pills"
            }
        }
    }
    public var paneStyle = PaneChromeStyle.header
    /// Hide text labels beside SF Symbol icons across toolbars, inspector, board, vault & patchbay.
    public var compactMode = false

    /// When on, the line between two panes can be dragged to resize them; off keeps every
    /// split at half.
    public var resizableSplits = true

    /// The studio layout (KRAMA_SPEC.md Phase 3b step 3): Krama opens with a toolbar on top,
    /// the panes list and search on the left and the inspector on the right. Off: the free
    /// tiled panes, side panels closed.
    public var studioLayout = true

    /// Show pane corners and chrome only on the hovered or soloed pane (plus focused code editor).
    public var hoverChromeOnly = false

    /// Open Spotlight Search in grid thumbnail view by default instead of a text list.
    public var searchDefaultGrid = false

    /// User-chosen folders indexed by the Phase 8.4 Vault & Asset Browser.
    public var vaultFolders: [String] = []

    /// How Moodboard/project file assets persist in `.studio.toml`: `"link"` (file paths) or `"embed"` (portable base64).
    public var boardAssetMode = "link"
    public static let boardAssetModes = ["link", "embed"]
    /// Keep the popped-out Floating Moodboard window above Workbench, Patchbay, and other apps.
    public var boardAlwaysOnTop = true
    /// Hide macOS titlebar/button chrome on the popped-out Floating Moodboard window.
    public var boardBorderless = false

    /// Float the main Krama window above other apps (`NSWindow.Level.floating`).
    public var windowAlwaysOnTop = false
    /// Remove macOS window titlebar/border chrome for the main Krama window.
    public var windowBorderless = false

    /// Maximum number of Undo/Snapshot history entries kept in memory.
    public var historyLimit = 500
    public static let historyLimits = 10...5000

    /// Code over its shader (KRAMA_SPEC.md Phase 3b step 4): a code pane shows the running
    /// shader behind its text, which has no background of its own.
    public var codeOverShader = false

    /// Background opacity behind code when `codeOverShader` is on (`0.0...0.9`).
    public var codeOverShaderDim = 0.35

    /// Save code editor buffers automatically after live compilation when unchanged on disk.
    public var codeAutoSave = false

    /// Seconds after typing stops before live shader compilation runs (`0.05...2.0`).
    public var codeCompileDelay = 0.5

    /// Default format when creating a new shader with no extension (`"fs"` or `"metal"`).
    public var codeDefaultFormat = "fs"
    public static let codeFormats = ["fs", "metal"]

    /// Extra directories searched when resolving `#include "..."` directives in `.fs`, `.glsl`, and `.metal` shaders.
    /// `~/Library/Application Support/Krama/includes` is always searched automatically.
    public var codeIncludePaths: [String] = []

    /// `krm events` (KRAMA_SPEC.md Phase 4 item 8): off unless turned on, so nothing can
    /// follow what happens in Krama without the user's say.
    public var agentEvents = false

    /// Allow commands marked `.externalSideEffect` (`krm new`, `krm agent`).
    public var agentsAllowExternal = true

    /// Default agent launched by `Cmd+Shift+A`, inline `Cmd+Shift+K`, and empty `krm agent`.
    public var agentsDefault = "claude"
    public static let agentNames = ["claude", "gemini", "antigravity"]

    /// Automatically record a snapshot before applying agent prompts or edits.
    public var agentsAutoSnapshot = true

    /// Enable Krama's built-in MCP server bridge (`krm mcp-stdio` / `krm mcp-http`).
    public var mcpServerEnabled = true
    /// Selected MCP client target in Settings › Agents ("claude_desktop", "claude_code", or "antigravity").
    public var mcpClient = "claude_code"
    public static let mcpClients = ["claude_desktop", "claude_code", "antigravity"]

    /// Local AI (Phase 12): OpenAI-compatible local server endpoint ("auto", "http://127.0.0.1:8000/v1", etc.).
    public var localAIEndpoint = "auto"
    /// Optional Bearer API key for local AI servers that require auth (e.g. oMLX).
    public var localAIAPIKey = ""
    /// Default local MLX / VLM / LLM model ID ("auto" picks the first loaded server model, preferring VLM for images).
    public var localAIModel = "auto"
    /// Max tokens generated per local AI node completion.
    public var localAIMaxTokens = 1024

    /// OSC on this Mac only (127.0.0.1): Krama listens on `inPort` and sends to `outPort`.
    public var oscInPort = 9000
    public var oscOutPort = 9001
    public var oscQueryEnabled = true
    public var oscQueryPort = 9002
    public static let oscPorts = 1024...65535

    /// Center deadzone for analog thumbsticks (`0.0...0.4`).
    public var gamepadDeadzone = 0.05

    /// Syphon server name prefix for shared nodes and per-node "Publish to Syphon".
    public var syphonServerPrefix = "Krama"

    /// Automatically publish newly added visual panes over Syphon.
    public var syphonAutoPublish = false

    /// Optional custom path to `libndi.dylib` (empty = standard NDI Runtime paths).
    public var ndiRuntimePath = ""

    /// Default capture frame rate for `LiveAppNode` (`5...120`).
    public var captureFPS = 60

    /// Include mouse cursor in `LiveAppNode` window capture by default.
    public var captureShowCursor = false

    /// Starting clock tempo in beats per minute (`20...300`).
    public var defaultBPM = 120.0

    /// Exponential smoothing for `/audio/...` signals (`0.0` = raw, up to `0.95`).
    public var audioSmoothing = 0.0

    /// Mute newly added preview panes by default so they start silent.
    public var mutePreviewsByDefault = false

    /// Preferred canvas frame rate in frames per second (`15...240`).
    public var targetFPS = 60
    public static let fpsChoices = [30, 60, 120]

    /// Resolution multiplier for shader textures (`0.25...1.0`; terminal text stays sharp).
    public var renderScale = 1.0
    public static let renderScaleChoices = [0.5, 0.75, 1.0]

    /// Shader texture output sizing (`"match"` fits the pane; fixed dimensions stay independent
    /// of Krama window size when broadcasting over Syphon/NDI).
    public var shaderResolution = "match"
    public static let shaderResolutions = ["match", "1280x720", "1920x1080", "1080x1920", "3840x2160"]

    /// Pixel size parsed from `shaderResolution`, or `nil` when matching the pane size.
    public var fixedShaderPixelSize: (width: Int, height: Int)? {
        guard shaderResolution != "match" else { return nil }
        let parts = shaderResolution.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    /// Default maximum side in pixels for `krm screenshot` when `--max` is omitted (`0` = full size).
    public var screenshotMax = 1280
    public static let screenshotMaxRange = 0...4096

    // MARK: - General & Audio Extensions

    /// Confirm before quitting when closing the last pane or quitting with unsaved changes / active output.
    public var confirmCloseLastPane = false
    /// Default resize/fit mode for newly opened media panes (`"contain"`, `"fill"`, `"actual"`, `"stretch"`).
    public var defaultMediaFit = "contain"
    public static let mediaFitChoices = ["contain", "fill", "actual", "stretch"]
    /// Loop newly opened video and clip panes by default.
    public var videoLoopByDefault = true
    /// Automatically reopen the last workspace (`studio.toml`) when Krama launches.
    public var reopenLastWorkspace = false
    /// Input gain multiplier for `/audio/...` reactivity signals (`0.25...4.0`).
    public var audioGain = 1.0
    /// Pause rendering for minimized preview panes unless wired to an active output or Syphon/NDI feed.
    public var pauseMinimizedPreviews = false

    // MARK: - Show & Deck Defaults (Phases 6.1–6.5)

    /// Default Show Deck layer count (`1...12`).
    public var deckLayers = 3
    public static let deckLayerChoices = [3, 4, 6, 8]
    /// Default Show Deck column count (`2...16`).
    public var deckColumns = 4
    public static let deckColumnChoices = [4, 6, 8, 12]
    /// Default clip launch quantization (`"free"`, `"beat1"`, `"beat2"`, `"bar1"`, `"bar2"`, `"bar4"`).
    public var deckDefaultQuantize = LaunchQuantization.free.rawValue
    /// Default clip autopilot action (`"off"`, `"next"`, `"previous"`, `"random"`, `"first"`).
    public var deckDefaultAutopilot = ClipAutopilot.off.rawValue
    /// Enable beat sync automatically on newly assigned deck clips.
    public var deckDefaultBeatSync = false
    /// Open Show Deck with blind Preview staging enabled by default.
    public var deckBlindPreview = false

    /// Default layer count when opening a new Mix node (`2...8`).
    public var mixDefaultLayers = 4
    public static let mixLayerChoices = [2, 4, 6, 8]
    /// Default blend mode for newly opened Mix node layers.
    public var mixDefaultBlend = BlendMode.normal.rawValue
    /// Crossfader response curve (`"linear"`, `"equal_power"`, `"cut"`).
    public var mixCrossfaderCurve = "linear"
    public static let crossfaderCurves = ["linear", "equal_power", "cut"]

    /// Default fade duration in seconds for newly captured cues (`0.0...10.0`).
    public var cueDefaultFade = 1.0
    /// When `Space` advances to the next cue (`"deck"`, `"always"`, `"show_mode"`).
    public var cueSpaceTrigger = "deck"
    public static let cueSpaceTriggers = ["deck", "always", "show_mode"]
    /// Ask before removing a cue in the Show Deck.
    public var cueConfirmDelete = true

    /// Default Control Surface scope (`"auto"`, `"pinned"`, `"focused"`).
    public var controlSurfaceDefaultScope = ControlSurfaceState.Scope.auto.rawValue
    /// Persist pinned controls and presentation panes per workspace folder.
    public var controlSurfaceRememberWorkspace = true

    /// Require confirmation before unlocking Show Mode.
    public var showModeConfirmUnlock = true
    /// Automatically recover stalled display link or closed external Output windows during Kiosk/Show Mode.
    public var showModeWatchdogRecover = true
    /// Watchdog poll / stall detection interval in seconds (`1.0...30.0`).
    public var showModeWatchdogSeconds = 5.0

    // MARK: - Output, Recording & Surface Mapping (Phases 5.4, 5.5, 6.6)

    /// Default target for new Output windows (`"window"` or 1-based display index string).
    public var outputDefaultTarget = "window"
    /// Display mode on secondary/external displays (`"borderless"` or `"windowed"`).
    public var outputDisplayMode = "borderless"
    public static let outputDisplayModes = ["borderless", "windowed"]
    /// Show SMPTE-style test pattern on newly opened Output panes.
    public var outputTestPattern = false
    /// Pause upstream nodes exclusively feeding a blacked-out Output window.
    public var outputPauseUpstreamOnBlackout = false

    /// Default destination directory for GPU movie recordings (empty = `~/Movies`).
    public var recordFolder = ""
    /// Default GPU recording codec (`"prores"`, `"prores4444"`, `"hevc"`, `"h264"`).
    public var recordCodec = "prores"
    public static let recordCodecs = ["prores", "prores4444", "hevc", "h264"]
    /// Nominal recording frame rate (`0` = match canvas, or `24`, `30`, `60`).
    public var recordFPS = 0
    public static let recordFPSChoices = [0, 24, 30, 60]
    /// Default target when clicking the toolbar REC button (`"canvas"`, `"focused"`, `"program"`).
    public var recordSource = "canvas"
    public static let recordSources = ["canvas", "focused", "program"]

    /// Default composition aspect ratio for newly opened `SurfaceNode` panes.
    public var surfaceDefaultAspect = AspectTarget.native.rawValue
    /// Default mesh warp grid resolution (`cols × rows`, `2...6`).
    public var surfaceMeshResolution = 3
    public static let surfaceMeshResolutions = [2, 3, 4, 6]
    /// Default soft-edge blending gamma for `SurfaceNode` slices (`1.0...3.0`).
    public var surfaceEdgeBlendGamma = 2.2
    /// Show calibration wireframe & handle guides on newly opened `SurfaceNode` panes.
    public var surfaceCalibrationGrid = true
    /// Metal warp mesh subdivision density per slice (`8`, `16`, or `32`).
    public var surfaceMeshSubdivisions = 16
    public static let surfaceSubdivisionChoices = [8, 16, 32]
    /// Snap surface quad/mesh handles to guides when dragging.
    public var surfaceSnapHandles = false

    // MARK: 3D Stage viewport defaults (`[stage3d]`)
    public static let stageRenderEngines = ["satin"]
    public static let stageTonemappingModes = ["ACES", "AgX", "None"]
    public static let stageRenderPasses = ["lit", "wireframe", "normals", "uv", "depth", "albedo", "roughness", "metallic"]
    /// Active 3D Stage render engine backend (Satin 4× MSAA Linear HDR).
    public var stageRenderEngine = "satin"
    /// Cast real-time directional shadows in the Satin PBR 3D Stage.
    public var stageSatinShadows = true
    /// Enable studio HDRI image-based lighting (IBL) in the Satin PBR 3D Stage.
    public var stageSatinIBL = true
    /// Show matte shadow-catching studio floor plane in the Satin PBR 3D Stage.
    public var stageSatinFloor = true
    /// Enable XeGTAO screen-space ambient occlusion in the Satin PBR 3D Stage (switches to 1× MRT).
    public var stageSatinSSAO = false
    /// Enable Bokeh depth of field in the Satin PBR 3D Stage.
    public var stageSatinDoF = false
    /// Show the HDRI environment skybox dome behind the Satin PBR 3D Stage.
    public var stageSatinSkybox = false
    /// Tone mapping operator applied after HDR bloom (`"ACES"`, `"AgX"`, or `"None"`).
    public var stageTonemapping = "ACES"
    /// Global 3D Stage exposure before tone mapping.
    public var stageExposure: Double = 1.0
    /// Enable Jimenez 2014 physically-based HDR bloom before tone mapping.
    public var stageBloom = true
    /// HDR bloom blend intensity.
    public var stageBloomIntensity: Double = 0.25
    /// HDR radiance threshold for bloom extraction.
    public var stageBloomThreshold: Double = 1.0
    /// HDR bloom tent-filter radius multiplier.
    public var stageBloomRadius: Double = 1.0
    /// Shading / debug pass used by `Model3DNode` pane previews and the 3D Stage lens.
    public var stageRenderPass = "lit"
    /// Show reference ground grid in 3D viewports.
    public var stageShowGrid = true
    /// Show RGB world XYZ origin axes in 3D viewports.
    public var stageShowAxes = true
    /// Background hex color (`#RRGGBB`) for 3D viewports.
    public var stageBackground = "#12151C"

    /// Automatically check GitHub Releases for newer versions of Krama on launch and daily.
    public var autoCheckUpdates = true
    /// Automatically download and install newer `.dmg` releases without prompting.
    /// When `false` and `autoCheckUpdates` is `true`, Krama opens a floating update reminder window.
    public var autoInstallUpdates = false
    /// GitHub `owner/repo` slug used for update checks (defaults to the official Krama repo).
    public var updateRepo = KramaUpdateChecker.defaultRepo
    /// Semantic version the user chose to skip from reminder prompts (e.g. `"0.2.0"`).
    public var skippedUpdateVersion = ""

    public init() {}

    /// This configuration with a theme chosen: its name, and its colours (unless `custom`).
    public func withTheme(_ theme: Theme, darkMode: Bool) -> KramaConfig {
        var c = self
        c.theme = theme
        if let colors = theme.colors(darkMode: darkMode) {
            c.terminal.foreground = colors.foreground
            c.terminal.background = colors.background
            c.terminal.selection = colors.selection
        }
        return c
    }

    /// Where the one settings file lives, relative to the home folder.
    public static let standardPath = "Library/Application Support/Krama/config.toml"

    /// The settings as the text of config.toml, with a note on each one. Krama writes this
    /// on first launch (with the defaults) and whenever Settings changes a value.
    public var tomlText: String {
        func clean(_ n: Double) -> String { n.rounded() == n ? String(Int(n)) : String(n) }
        let size = clean(terminal.fontSize)
        let family = terminal.fontFamily.replacingOccurrences(of: "\"", with: "")  // the reader has no escapes
        return """
            # Krama settings. This is the only settings file Krama reads:
            #   ~/Library/Application Support/Krama/config.toml
            # The easy way to change them is Krama > Settings... (Cmd+,), which applies changes
            # at once and rewrites this file, so notes you add here yourself are not kept.
            # Editing this file by hand also works; restart Krama afterwards. Delete a line to
            # go back to its default. Lines starting with # are notes.

            [terminal]
            # Any installed font, in quotes.
            font_family = "\(family)"
            # A number from 6 to 96.
            font_size = \(size)
            # Colours as "#RRGGBB".
            foreground = "\(terminal.foreground.hex)"
            background = "\(terminal.background.hex)"
            selection = "\(terminal.selection.hex)"

            [theme]
            # One of "krama", "system", "dark", "light", "minimal", "y2k", "retro", or "custom".
            # Choosing a theme in Settings sets the three colours above; "system" follows
            # macOS light or dark mode. "custom" means the colours above were set by hand.
            name = "\(theme.rawValue)"
            # "full" colours pane headers, borders and Inspector sliders by node category;
            # "dots" keeps category colours to compact indicator dots and uses one accent.
            node_colors = "\(nodeColorMode.rawValue)"

            [panes]
            # "header" draws a 22pt technical bar above each pane; "pills" keeps panes
            # full-bleed inside a dark gutter with floating dark-glass corner pills.
            style = "\(paneStyle.rawValue)"
            # true shows symbols without text labels on icon+word toolbar/pill buttons.
            compact_mode = \(compactMode)
            # true lets you drag the line between two panes to resize them;
            # false keeps every split at half.
            resizable = \(resizableSplits)
            # true opens Krama with a toolbar, the panes list and search on the left and the
            # inspector on the right; false opens just the panes.
            studio_layout = \(studioLayout)
            # true hides pane corners and chrome unless a pane is hovered or soloed.
            hover_chrome_only = \(hoverChromeOnly)
            # true confirms before quitting when closing the last pane or quitting with unsaved work/live output.
            confirm_quit_on_close = \(confirmCloseLastPane)

            [media]
            # Default resize/fit mode for newly opened image, video, clip, and window-capture panes.
            default_fit = "\(defaultMediaFit)"
            # true loops newly opened video and clip panes by default.
            loop_videos = \(videoLoopByDefault)

            [session]
            # true reopens the last studio show manifest on launch when available.
            reopen_last_workspace = \(reopenLastWorkspace)

            [search]
            # true opens Spotlight Search in thumbnail grid view by default.
            default_grid = \(searchDefaultGrid)

            [vault]
            # Semicolon-separated folders indexed by the Vault & Asset Browser.
            folders = "\(vaultFolders.map { $0.replacingOccurrences(of: "\"", with: "") }.joined(separator: ";"))"

            [board]
            # How project assets are saved in .studio.toml ("link" = file path, "embed" = inline base64).
            asset_mode = "\(boardAssetMode)"
            # true keeps the popped-out Floating Moodboard window above Workbench, Patchbay & other apps.
            always_on_top = \(boardAlwaysOnTop)
            # true hides titlebar & buttons on the popped-out Floating Moodboard window.
            borderless = \(boardBorderless)

            [window]
            # true floats Krama above other macOS windows.
            always_on_top = \(windowAlwaysOnTop)
            # true hides standard window chrome (borderless mode).
            borderless = \(windowBorderless)

            [history]
            # Maximum number of Undo/Snapshot entries kept in memory (10 to 5000).
            limit = \(historyLimit)

            [code]
            # true shows a shader's running picture behind its code in the code editor pane.
            over_shader = \(codeOverShader)
            # Background dimming behind code when over_shader is on (0.0 to 0.9).
            over_shader_dim = \(clean(codeOverShaderDim))
            # true saves code editor changes to disk automatically after live compilation.
            auto_save = \(codeAutoSave)
            # Seconds after typing stops before live shader compilation triggers (0.05 to 2.0).
            compile_delay = \(clean(codeCompileDelay))
            # Default shader format when creating a shader without an extension ("fs" or "metal").
            default_format = "\(codeDefaultFormat)"
            # Semicolon-separated extra directories searched for shader #include "..." (e.g. LYGIA).
            include_paths = "\(codeIncludePaths.map { $0.replacingOccurrences(of: "\"", with: "") }.joined(separator: ";"))"

            [drop]
            # What dropping a file on Krama does (from the search panel, Finder or another app):
            #   "path"    types the file's path into the terminal, ready for a command
            #   "preview" opens images, video and audio as previews on the canvas
            # Holding Option while dropping does the other one.
            action = "\(dropAction.rawValue)"

            [osc]
            # OSC on this Mac only (127.0.0.1), for TouchDesigner and other apps here.
            # Krama listens on in_port and sends to out_port. Numbers from 1024 to 65535.
            in_port = \(oscInPort)
            out_port = \(oscOutPort)
            # OSCQuery HTTP/JSON server exposing Krama's live parameter tree.
            oscquery_enabled = \(oscQueryEnabled)
            oscquery_port = \(oscQueryPort)

            [gamepad]
            # Center deadzone for analog thumbsticks (0.0 to 0.4).
            deadzone = \(clean(gamepadDeadzone))

            [syphon]
            # Prefix used when publishing node outputs as Syphon servers.
            server_prefix = "\(syphonServerPrefix.replacingOccurrences(of: "\"", with: ""))"
            # true automatically publishes newly added visual panes as Syphon servers.
            auto_publish = \(syphonAutoPublish)

            [ndi]
            # Optional custom path to libndi.dylib (empty uses standard system locations).
            runtime_path = "\(ndiRuntimePath.replacingOccurrences(of: "\"", with: ""))"

            [capture]
            # Default capture frame rate for Live App window panes (5 to 120).
            fps = \(captureFPS)
            # true includes the pointer cursor in captured macOS windows.
            show_cursor = \(captureShowCursor)

            [agents]
            # true lets `krm events` (and agents) follow what happens in Krama as it happens.
            events = \(agentEvents)
            # true allows commands with external side effects (`krm new`, `krm agent`).
            allow_external = \(agentsAllowExternal)
            # Default AI agent CLI ("claude", "gemini", or "antigravity").
            default_agent = "\(agentsDefault)"
            # true saves a snapshot before an AI agent prompt runs.
            auto_snapshot = \(agentsAutoSnapshot)
            # true accepts MCP server tool calls from external clients (Claude Desktop, Claude Code, Antigravity).
            mcp_server = \(mcpServerEnabled)
            # Selected MCP client in Settings › Agents ("claude_desktop", "claude_code", or "antigravity").
            mcp_client = "\(mcpClient)"
            # Local AI server base URL ("auto" probes oMLX :8000, LM Studio :1234, MLX :8080, Ollama :11434).
            local_ai_endpoint = "\(localAIEndpoint)"
            # Optional Bearer API key for local AI servers (e.g. oMLX).
            local_ai_api_key = "\(localAIAPIKey.replacingOccurrences(of: "\"", with: ""))"
            # Default local MLX / VLM / LLM model ID ("auto" uses loaded server model).
            local_ai_model = "\(localAIModel)"
            # Max tokens per local AI completion (32 to 4096).
            local_ai_max_tokens = \(localAIMaxTokens)

            [audio]
            # Starting clock tempo in beats per minute (20 to 300).
            default_bpm = \(clean(defaultBPM))
            # Exponential smoothing for /audio/... signals (0.0 = raw, up to 0.95).
            smoothing = \(clean(audioSmoothing))
            # Gain multiplier for /audio/... signals (0.25 to 4.0).
            input_gain = \(clean(audioGain))
            # true mutes newly added preview panes by default.
            mute_previews_by_default = \(mutePreviewsByDefault)

            [deck]
            # Default Show Deck layer and column counts.
            layers = \(deckLayers)
            columns = \(deckColumns)
            # Default launch quantization ("free", "beat1", "beat2", "bar1", "bar2", "bar4").
            quantize = "\(deckDefaultQuantize)"
            # Default clip autopilot ("off", "next", "previous", "random", "first").
            autopilot = "\(deckDefaultAutopilot)"
            # true enables beat sync on newly assigned deck clips.
            beat_sync = \(deckDefaultBeatSync)
            # true opens Show Deck in blind Preview staging mode by default.
            blind_preview = \(deckBlindPreview)

            [mix]
            # Default layer count for newly opened Mix nodes (2 to 8).
            layers = \(mixDefaultLayers)
            # Default blend mode for Mix node layers.
            blend_mode = "\(mixDefaultBlend)"
            # Crossfader curve ("linear", "equal_power", or "cut").
            crossfader_curve = "\(mixCrossfaderCurve)"

            [cue]
            # Default fade duration in seconds for newly captured cues (0.0 to 10.0).
            default_fade = \(clean(cueDefaultFade))
            # When Space advances to the next cue ("deck", "always", or "show_mode").
            space_trigger = "\(cueSpaceTrigger)"
            # true confirms before deleting a cue in Show Deck.
            confirm_delete = \(cueConfirmDelete)

            [control_surface]
            # Default Control Surface scope ("auto", "pinned", or "focused").
            default_scope = "\(controlSurfaceDefaultScope)"
            # true saves and restores pinned controls and presentation panes per workspace.
            remember_workspace = \(controlSurfaceRememberWorkspace)

            [show_mode]
            # true requires confirmation before unlocking Show Mode.
            confirm_unlock = \(showModeConfirmUnlock)
            # true lets the Kiosk watchdog recover closed Output windows and stalled frames.
            watchdog_recover = \(showModeWatchdogRecover)
            # Watchdog poll interval in seconds (1.0 to 30.0).
            watchdog_seconds = \(clean(showModeWatchdogSeconds))

            [output]
            # Default target for new Output windows ("window" or display index like "1", "2").
            default_target = "\(outputDefaultTarget.replacingOccurrences(of: "\"", with: ""))"
            # Display mode on external displays ("borderless" or "windowed").
            display_mode = "\(outputDisplayMode)"
            # true opens new Output panes with the alignment test pattern visible.
            test_pattern = \(outputTestPattern)
            # true pauses upstream nodes exclusively feeding a blacked-out Output window.
            pause_on_blackout = \(outputPauseUpstreamOnBlackout)

            [recording]
            # Destination folder for GPU movie recordings (empty = ~/Movies).
            folder = "\(recordFolder.replacingOccurrences(of: "\"", with: ""))"
            # Default codec ("prores", "prores4444", "hevc", or "h264").
            codec = "\(recordCodec)"
            # Nominal recording frame rate (0 = match canvas, or 24, 30, 60).
            fps = \(recordFPS)
            # Default source when clicking toolbar REC ("canvas", "focused", or "program").
            default_source = "\(recordSource)"

            [mapping]
            # Default composition aspect for new Surface Warp panes.
            default_aspect = "\(surfaceDefaultAspect)"
            # Default mesh warp grid resolution (2 to 12).
            mesh_resolution = \(surfaceMeshResolution)
            # Default soft-edge blend gamma (1.0 to 3.0).
            edge_blend_gamma = \(clean(surfaceEdgeBlendGamma))
            # true shows the calibration grid and control handles on new Surface Warp panes.
            calibration_grid = \(surfaceCalibrationGrid)
            # Metal warp mesh subdivisions per slice (8, 16, or 32).
            mesh_subdivisions = \(surfaceMeshSubdivisions)
            # true snaps dragged warp handles to grid/guide increments.
            snap_handles = \(surfaceSnapHandles)

            [stage3d]
            # 3D Stage render engine backend ("satin" — 4× MSAA Linear HDR PBR).
            render_engine = "\(stageRenderEngine)"
            # true casts real-time directional shadows in Satin PBR mode.
            satin_shadows = \(stageSatinShadows)
            # true enables studio HDRI image-based lighting in Satin PBR mode.
            satin_ibl = \(stageSatinIBL)
            # true shows a matte shadow-catching studio floor plane in Satin PBR mode.
            satin_floor = \(stageSatinFloor)
            # true enables XeGTAO screen-space ambient occlusion in Satin PBR mode (switches to 1× MRT).
            satin_ssao = \(stageSatinSSAO)
            # true enables Bokeh depth of field in Satin PBR mode.
            satin_dof = \(stageSatinDoF)
            # true renders the HDRI skybox dome behind the 3D Stage in Satin PBR mode.
            satin_skybox = \(stageSatinSkybox)
            # Final HDR tone-mapping curve ("ACES", "AgX", or "None").
            tonemapping = "\(stageTonemapping)"
            # Camera exposure before tone mapping (0.1 to 5.0).
            exposure = \(clean(stageExposure))
            # true enables Jimenez physically-based HDR bloom before tone mapping.
            bloom = \(stageBloom)
            # HDR bloom intensity (0.0 to 2.0).
            bloom_intensity = \(clean(stageBloomIntensity))
            # HDR bloom radiance threshold (0.0 to 5.0).
            bloom_threshold = \(clean(stageBloomThreshold))
            # HDR bloom tent-filter radius (0.25 to 3.0).
            bloom_radius = \(clean(stageBloomRadius))
            # Shading or inspection pass ("lit", "wireframe", "normals", "uv", "depth", "albedo", "roughness", or "metallic").
            render_pass = "\(stageRenderPass)"
            # true draws the reference ground grid in 3D viewports.
            show_grid = \(stageShowGrid)
            # true draws the RGB world XYZ axes at the origin.
            show_axes = \(stageShowAxes)
            # 3D viewport background colour ("#RRGGBB").
            background = "\(stageBackground)"

            [performance]
            # Preferred canvas frame rate in FPS (15 to 240; 30, 60 or 120 recommended).
            target_fps = \(targetFPS)
            # Resolution multiplier for shader textures (0.25 to 1.0; terminal text stays sharp).
            render_scale = \(clean(renderScale))
            # Shader output size ("match", "1280x720", "1920x1080", "1080x1920", or "3840x2160").
            shader_resolution = "\(shaderResolution)"
            # Default longest side in pixels for `krm screenshot` (0 to 4096; 0 = full size).
            screenshot_max = \(screenshotMax)
            # true pauses minimized preview panes unless wired to an Output, Syphon, or NDI feed.
            pause_minimized = \(pauseMinimizedPreviews)

            [updates]
            # true checks GitHub Releases for a newer version of Krama on launch and daily.
            auto_check = \(autoCheckUpdates)
            # true downloads and installs newer releases automatically; false shows a floating reminder window.
            auto_install = \(autoInstallUpdates)
            # GitHub repository in "owner/repo" format for release checks (defaults to "ritual-coder/krama").
            repo = "\(updateRepo.replacingOccurrences(of: "\"", with: ""))"
            # Version string skipped by the user from automatic reminder popups.
            skipped_version = "\(skippedUpdateVersion.replacingOccurrences(of: "\"", with: ""))"

            """
    }

    /// The file Krama writes on first launch when there is none: every setting at its default.
    public static var template: String { KramaConfig().tomlText }

    public init(toml text: String) throws {
        let table = try TOMLSubset.parse(text)
        func bool(_ section: String, _ key: String, into target: inout Bool) throws {
            guard let v = table[section]?[key] else { return }
            guard case .bool(let on) = v else { throw ConfigError(line: 0, message: "\(section).\(key) must be true or false") }
            target = on
        }
        func number(_ section: String, _ key: String, in range: ClosedRange<Double>, into target: inout Double) throws {
            guard let v = table[section]?[key] else { return }
            guard case .number(let n) = v, range.contains(n) else {
                throw ConfigError(line: 0, message: "\(section).\(key) must be a number from \(range.lowerBound) to \(range.upperBound)")
            }
            target = n
        }
        func whole(_ section: String, _ key: String, in range: ClosedRange<Int>, into target: inout Int) throws {
            guard let v = table[section]?[key] else { return }
            guard case .number(let n) = v, let i = Int(exactly: n), range.contains(i) else {
                throw ConfigError(line: 0, message: "\(section).\(key) must be a whole number from \(range.lowerBound) to \(range.upperBound)")
            }
            target = i
        }
        func choice(_ section: String, _ key: String, allowed: [String], into target: inout String) throws {
            guard let v = table[section]?[key] else { return }
            guard case .string(let s) = v, allowed.contains(s) else {
                let list = allowed.map { "\"\($0)\"" }.joined(separator: ", ")
                throw ConfigError(line: 0, message: "\(section).\(key) must be one of \(list)")
            }
            target = s
        }

        func stringValue(_ section: String, _ key: String, into target: inout String) throws {
            guard let v = table[section]?[key] else { return }
            guard case .string(let s) = v else { throw ConfigError(line: 0, message: "\(section).\(key) must be a string") }
            target = s
        }

        if let v = table["theme"]?["name"] {
            guard case .string(let s) = v, let name = Theme(rawValue: s) else {
                throw ConfigError(line: 0, message: "theme.name must be one of " + Theme.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", "))
            }
            theme = name
        }
        if let v = table["theme"]?["node_colors"] {
            guard case .string(let s) = v, let mode = NodeColorMode(rawValue: s) else {
                throw ConfigError(line: 0, message: "theme.node_colors must be \"full\" or \"dots\"")
            }
            nodeColorMode = mode
        }
        if let v = table["panes"]?["style"] {
            guard case .string(let s) = v, let style = PaneChromeStyle(rawValue: s) else {
                throw ConfigError(line: 0, message: "panes.style must be \"header\" or \"pills\"")
            }
            paneStyle = style
        }
        try bool("panes", "compact_mode", into: &compactMode)
        try bool("panes", "resizable", into: &resizableSplits)
        try bool("panes", "studio_layout", into: &studioLayout)
        try bool("panes", "hover_chrome_only", into: &hoverChromeOnly)
        try bool("panes", "confirm_quit_on_close", into: &confirmCloseLastPane)
        try choice("media", "default_fit", allowed: Self.mediaFitChoices, into: &defaultMediaFit)
        try bool("media", "loop_videos", into: &videoLoopByDefault)
        try bool("session", "reopen_last_workspace", into: &reopenLastWorkspace)
        try bool("search", "default_grid", into: &searchDefaultGrid)
        var rawVaultFolders = ""
        try stringValue("vault", "folders", into: &rawVaultFolders)
        if !rawVaultFolders.isEmpty {
            vaultFolders = rawVaultFolders.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        try choice("board", "asset_mode", allowed: Self.boardAssetModes, into: &boardAssetMode)
        try bool("board", "always_on_top", into: &boardAlwaysOnTop)
        try bool("board", "borderless", into: &boardBorderless)
        try bool("window", "always_on_top", into: &windowAlwaysOnTop)
        try bool("window", "borderless", into: &windowBorderless)
        try whole("history", "limit", in: Self.historyLimits, into: &historyLimit)
        try bool("code", "over_shader", into: &codeOverShader)
        try number("code", "over_shader_dim", in: 0.0...0.9, into: &codeOverShaderDim)
        try bool("code", "auto_save", into: &codeAutoSave)
        try number("code", "compile_delay", in: 0.05...2.0, into: &codeCompileDelay)
        try choice("code", "default_format", allowed: Self.codeFormats, into: &codeDefaultFormat)
        var rawIncludePaths = ""
        try stringValue("code", "include_paths", into: &rawIncludePaths)
        if !rawIncludePaths.isEmpty {
            codeIncludePaths = rawIncludePaths.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let v = table["drop"]?["action"] {
            guard case .string(let s) = v, let action = DropAction(rawValue: s) else {
                throw ConfigError(line: 0, message: "drop.action must be \"path\" or \"preview\"")
            }
            dropAction = action
        }
        try whole("osc", "in_port", in: Self.oscPorts, into: &oscInPort)
        try whole("osc", "out_port", in: Self.oscPorts, into: &oscOutPort)
        try bool("osc", "oscquery_enabled", into: &oscQueryEnabled)
        try whole("osc", "oscquery_port", in: Self.oscPorts, into: &oscQueryPort)
        try number("gamepad", "deadzone", in: 0.0...0.4, into: &gamepadDeadzone)
        try stringValue("syphon", "server_prefix", into: &syphonServerPrefix)
        try bool("syphon", "auto_publish", into: &syphonAutoPublish)
        try stringValue("ndi", "runtime_path", into: &ndiRuntimePath)
        try whole("capture", "fps", in: 5...120, into: &captureFPS)
        try bool("capture", "show_cursor", into: &captureShowCursor)
        try bool("agents", "events", into: &agentEvents)
        try bool("agents", "allow_external", into: &agentsAllowExternal)
        try choice("agents", "default_agent", allowed: Self.agentNames, into: &agentsDefault)
        try bool("agents", "auto_snapshot", into: &agentsAutoSnapshot)
        try bool("agents", "mcp_server", into: &mcpServerEnabled)
        try choice("agents", "mcp_client", allowed: Self.mcpClients, into: &mcpClient)
        try stringValue("agents", "local_ai_endpoint", into: &localAIEndpoint)
        try stringValue("agents", "local_ai_api_key", into: &localAIAPIKey)
        try stringValue("agents", "local_ai_model", into: &localAIModel)
        try whole("agents", "local_ai_max_tokens", in: 32...8192, into: &localAIMaxTokens)
        try number("audio", "default_bpm", in: 20.0...300.0, into: &defaultBPM)
        try number("audio", "smoothing", in: 0.0...0.95, into: &audioSmoothing)
        try number("audio", "input_gain", in: 0.25...4.0, into: &audioGain)
        try bool("audio", "mute_previews_by_default", into: &mutePreviewsByDefault)
        try whole("deck", "layers", in: 1...12, into: &deckLayers)
        try whole("deck", "columns", in: 2...16, into: &deckColumns)
        try choice("deck", "quantize", allowed: LaunchQuantization.allCases.map(\.rawValue), into: &deckDefaultQuantize)
        try choice("deck", "autopilot", allowed: ClipAutopilot.allCases.map(\.rawValue), into: &deckDefaultAutopilot)
        try bool("deck", "beat_sync", into: &deckDefaultBeatSync)
        try bool("deck", "blind_preview", into: &deckBlindPreview)
        try whole("mix", "layers", in: 2...8, into: &mixDefaultLayers)
        try choice("mix", "blend_mode", allowed: BlendMode.allCases.map(\.rawValue), into: &mixDefaultBlend)
        try choice("mix", "crossfader_curve", allowed: Self.crossfaderCurves, into: &mixCrossfaderCurve)
        try number("cue", "default_fade", in: 0.0...10.0, into: &cueDefaultFade)
        try choice("cue", "space_trigger", allowed: Self.cueSpaceTriggers, into: &cueSpaceTrigger)
        try bool("cue", "confirm_delete", into: &cueConfirmDelete)
        try choice("control_surface", "default_scope", allowed: ControlSurfaceState.Scope.allCases.map(\.rawValue), into: &controlSurfaceDefaultScope)
        try bool("control_surface", "remember_workspace", into: &controlSurfaceRememberWorkspace)
        try bool("show_mode", "confirm_unlock", into: &showModeConfirmUnlock)
        try bool("show_mode", "watchdog_recover", into: &showModeWatchdogRecover)
        try number("show_mode", "watchdog_seconds", in: 1.0...30.0, into: &showModeWatchdogSeconds)
        try stringValue("output", "default_target", into: &outputDefaultTarget)
        try choice("output", "display_mode", allowed: Self.outputDisplayModes, into: &outputDisplayMode)
        try bool("output", "test_pattern", into: &outputTestPattern)
        try bool("output", "pause_on_blackout", into: &outputPauseUpstreamOnBlackout)
        try stringValue("recording", "folder", into: &recordFolder)
        try choice("recording", "codec", allowed: Self.recordCodecs, into: &recordCodec)
        if let v = table["recording"]?["fps"] {
            guard case .number(let n) = v, let i = Int(exactly: n), Self.recordFPSChoices.contains(i) else {
                throw ConfigError(line: 0, message: "recording.fps must be one of \(Self.recordFPSChoices.map(String.init).joined(separator: ", "))")
            }
            recordFPS = i
        }
        try choice("recording", "default_source", allowed: Self.recordSources, into: &recordSource)
        if let v = table["mapping"]?["default_aspect"] {
            guard case .string(let s) = v, let aspect = AspectTarget.from(label: s) else {
                let list = AspectTarget.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                throw ConfigError(line: 0, message: "mapping.default_aspect must be one of \(list)")
            }
            surfaceDefaultAspect = aspect.rawValue
        }
        try whole("mapping", "mesh_resolution", in: 2...6, into: &surfaceMeshResolution)
        try number("mapping", "edge_blend_gamma", in: 1.0...3.0, into: &surfaceEdgeBlendGamma)
        try bool("mapping", "calibration_grid", into: &surfaceCalibrationGrid)
        if let v = table["mapping"]?["mesh_subdivisions"] {
            guard case .number(let n) = v, let i = Int(exactly: n), Self.surfaceSubdivisionChoices.contains(i) else {
                throw ConfigError(line: 0, message: "mapping.mesh_subdivisions must be one of \(Self.surfaceSubdivisionChoices.map(String.init).joined(separator: ", "))")
            }
            surfaceMeshSubdivisions = i
        }
        try bool("mapping", "snap_handles", into: &surfaceSnapHandles)
        if let v = table["stage3d"]?["render_engine"] {
            guard case .string(let s) = v, s == "satin" || s == "krama" else {
                throw ConfigError(line: 0, message: "stage3d.render_engine must be \"satin\"")
            }
            // Legacy "krama" fast Metal renderer was retired in favour of Satin 4× MSAA HDR.
            stageRenderEngine = "satin"
        }
        try bool("stage3d", "satin_shadows", into: &stageSatinShadows)
        try bool("stage3d", "satin_ibl", into: &stageSatinIBL)
        try bool("stage3d", "satin_floor", into: &stageSatinFloor)
        try bool("stage3d", "satin_ssao", into: &stageSatinSSAO)
        try bool("stage3d", "satin_dof", into: &stageSatinDoF)
        try bool("stage3d", "satin_skybox", into: &stageSatinSkybox)
        if let v = table["stage3d"]?["tonemapping"] {
            guard case .string(let s) = v,
                  let matched = Self.stageTonemappingModes.first(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) else {
                throw ConfigError(line: 0, message: "stage3d.tonemapping must be one of \"ACES\", \"AgX\", \"None\"")
            }
            stageTonemapping = matched
        }
        try number("stage3d", "exposure", in: 0.1...5.0, into: &stageExposure)
        try bool("stage3d", "bloom", into: &stageBloom)
        try number("stage3d", "bloom_intensity", in: 0.0...2.0, into: &stageBloomIntensity)
        try number("stage3d", "bloom_threshold", in: 0.0...5.0, into: &stageBloomThreshold)
        try number("stage3d", "bloom_radius", in: 0.25...3.0, into: &stageBloomRadius)
        try choice("stage3d", "render_pass", allowed: Self.stageRenderPasses, into: &stageRenderPass)
        try bool("stage3d", "show_grid", into: &stageShowGrid)
        try bool("stage3d", "show_axes", into: &stageShowAxes)
        if let v = table["stage3d"]?["background"] {
            guard case .string(let s) = v, RGBColor(hex: s) != nil else {
                throw ConfigError(line: 0, message: "stage3d.background must look like \"#RRGGBB\"")
            }
            stageBackground = s.uppercased()
        }
        try whole("performance", "target_fps", in: 15...240, into: &targetFPS)
        try number("performance", "render_scale", in: 0.25...1.0, into: &renderScale)
        try choice("performance", "shader_resolution", allowed: Self.shaderResolutions, into: &shaderResolution)
        try whole("performance", "screenshot_max", in: Self.screenshotMaxRange, into: &screenshotMax)
        try bool("performance", "pause_minimized", into: &pauseMinimizedPreviews)
        try bool("updates", "auto_check", into: &autoCheckUpdates)
        try bool("updates", "auto_install", into: &autoInstallUpdates)
        try stringValue("updates", "repo", into: &updateRepo)
        try stringValue("updates", "skipped_version", into: &skippedUpdateVersion)
        guard let t = table["terminal"] else { return }
        // A key with the wrong type is an error rather than a silent default, so a typo
        // in the file does not look like "my setting is being ignored".
        func string(_ key: String) throws -> String? {
            guard let v = t[key] else { return nil }
            guard case .string(let s) = v else { throw ConfigError(line: 0, message: "terminal.\(key) must be a string") }
            return s
        }
        func color(_ key: String) throws -> RGBColor? {
            guard let s = try string(key) else { return nil }
            guard let c = RGBColor(hex: s) else { throw ConfigError(line: 0, message: "terminal.\(key) must look like \"#RRGGBB\"") }
            return c
        }
        if let v = try string("font_family") { terminal.fontFamily = v }
        if let v = t["font_size"] {
            guard case .number(let n) = v, (6...96).contains(n) else {
                throw ConfigError(line: 0, message: "terminal.font_size must be a number from 6 to 96")
            }
            terminal.fontSize = n
        }
        if let v = try color("foreground") { terminal.foreground = v }
        if let v = try color("background") { terminal.background = v }
        if let v = try color("selection") { terminal.selection = v }
    }
}

/// The built-in looks. Each sets the terminal's text, background and selection colours.
public enum Theme: String, Sendable, CaseIterable, Equatable {
    case krama, system, dark, light, minimal, y2k, retro, custom

    /// The themes offered in Settings, in order (`custom` is what hand-picked colours become).
    public static let choices: [Theme] = [.krama, .system, .dark, .light, .minimal, .y2k, .retro]

    public var title: String {
        switch self {
        case .krama: return "Krama"
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        case .minimal: return "Minimal"
        case .y2k: return "Y2K"
        case .retro: return "Retro"
        case .custom: return "Custom"
        }
    }

    public struct Colors: Sendable, Equatable {
        public var foreground: RGBColor, background: RGBColor, selection: RGBColor
        init(_ fg: String, _ bg: String, _ sel: String) {
            foreground = RGBColor(hex: fg)!; background = RGBColor(hex: bg)!; selection = RGBColor(hex: sel)!
        }
    }

    /// The nine canonical Patchbay node categories (menu grouping & node/card category colors).
    public enum PatchbayNodeCategory: String, CaseIterable, Sendable {
        case io = "I/O"
        case sensors = "Sensors"
        case ai = "AI"
        case data = "Data"
        case control = "Control"
        case audio = "Audio"
        case spatial = "Spatial"
        case texture = "Texture"
        case composite = "Composite"

        public var title: String { rawValue }

        public var summary: String {
            switch self {
            case .io:
                "The bridges connecting Krama to the physical world and local network."
            case .sensors:
                "Takes messy, heavy inputs like a webcam feed, trackpad, or lighting and distills them into clean 0.0–1.0 control signals."
            case .ai:
                "The machine learning and agent layer that executes prompts, queries local/remote models, and interacts with macOS via MCP."
            case .data:
                "The information layer handling raw text, structured files, CSV/JSON tables, HTTP fetches, and spreads (Yellow DAT wires)."
            case .control:
                "The nervous system handling math, timing, and 0.0–1.0 floats to drive animations and logic gates."
            case .audio:
                "The sound engine processing real-time buffers via AVAudioEngine and custom DSP patches."
            case .spatial:
                "The stage handling vectors, 3D meshes, lighting, cameras, and projection environments before rasterization."
            case .texture:
                "The 2D visual generation pipeline where images, video streams, and shaders resolve to an MTLTexture."
            case .composite:
                "The final convergence layer blending multiple textures, masks, and alphas into the output."
            }
        }

        /// Node kinds shown inside this category in the Patchbay `Nodes` menu.
        public var menuKinds: [String] {
            switch self {
            case .io: ["output", "camera-in", "syphon-in", "syphon-out", "ndi-in", "ndi-out", "osc-out", "midi-out", "dmx", "app", "web"]
            case .sensors: ["vision", "vision-pose"]
            case .ai: ["mlx", "agent"]
            case .data: ["monitor", "spread", "data-table", "http", "document"]
            case .control: ["clock", "time", "value", "random", "lfo", "sequencer", "math", "map", "counter", "compare", "gate", "sample-hold", "delay", "smooth", "trigger", "envelope"]
            case .audio: ["pd", "audio", "audio-bands"]
            case .spatial: ["shape3d", "text3d", "displace3d", "trail3d", "raymarch", "merge3d", "clone", "array3d", "particles3d", "pointmat", "cam3d", "light3d", "env3d", "mat3d", "render3d", "pass3d", "splat", "draft", "stage", "model", "surface"]
            case .texture: ["shape2d", "color", "mask", "noise", "ramp", "feedback", "transform", "level", "blur", "displace", "edge", "outline", "key", "lut", "shader-fs", "shader-glsl", "shader-metal", "shader-file", "media"]
            case .composite: ["blend", "mix", "switch", "cue", "timeline"]
            }
        }

        public static func category(forKind kind: String) -> PatchbayNodeCategory {
            switch kind.lowercased() {
            case "app", "web", "camera-in", "camerain", "webcam", "syphon-in", "syphon-out", "ndi-in", "ndi-out", "osc-out", "oscout", "midi-out", "midiout", "dmx", "dmx-out", "artnet", "art-net", "output":
                return .io
            case "vision", "vision-pose", "pose", "hand", "face":
                return .sensors
            case "terminal", "code", "mlx", "local-ai", "agent":
                return .ai
            case "monitor", "probe", "spread", "data-table", "http", "json", ".json", "html", ".html", "htm", ".htm", "document", "txt", ".txt", "text", ".text", "log", ".log", "md", ".md", "markdown", ".markdown", "pdf", ".pdf":
                return .data
            case "clock", "time", "value", "random", "lfo", "sequencer", "math", "map", "remap", "number-remap", "counter", "count", "compare", "cmp", "gate", "demux", "sample-hold", "samplehold", "sh", "s&h", "delay", "lag", "smooth", "trigger", "envelope":
                return .control
            case "pd", ".pd", "audio", "audio-bands", "audiobands", "bands", "beat", "onset", "wav", ".wav", "mp3", ".mp3", "aiff", ".aiff", "aif", ".aif", "m4a", ".m4a", "flac", ".flac", "aac", ".aac", "caf", ".caf":
                return .audio
            case "shape3d", "shape3", "geo", "text3d", "text3", "displace3d", "terrain", "heightmap", "trail3d", "trail", "ribbon", "raymarch", "sdf", "metaballs", "merge3d", "merge", "join3d", "group3d", "clone", "instance", "array3d", "array", "particles3d", "particles", "particle", "pointmat", "point_material", "pointmaterial", "cam3d", "camera3d", "camera", "cam", "light3d", "light", "env3d", "env", "hdri", "mat3d", "material", "pbr", "render3d", "render", "pass3d", "pass", "splat", ".splat", "draft", "stage", "venue", "surface", "model", "model3d",
                 "usd", ".usd", "usdz", ".usdz", "usda", ".usda", "usdc", ".usdc",
                 "obj", ".obj", "abc", ".abc", "gltf", ".gltf", "glb", ".glb",
                 "ply", ".ply", "stl", ".stl",
                 "3dm", ".3dm", "stp", ".stp", "step", ".step", "igs", ".igs", "iges", ".iges":
                return .spatial
            case "shape2d", "shape", "color", "mask", "noise", "ramp", "feedback", "trails", "transform", "xform", "transform2d", "level", "levels", "grade", "blur", "gaussian", "displace", "displacement", "warp", "edge", "sobel", "edges", "outline", "toon", "jfa", "silhouette", "key", "chromakey", "lumakey", "keyer", "lut", "cube", "lut3d", "shader", "shader-fs", "shader-glsl", "shader-metal", "shader-file", "media",
                 "fs", ".fs", "metal", ".metal", "glsl", ".glsl", "frag", ".frag", "vert", ".vert", "vs", ".vs",
                 "video", "mov", ".mov", "mp4", ".mp4", "m4v", ".m4v", "clip",
                 "image", "png", ".png", "jpg", ".jpg", "jpeg", ".jpeg", "gif", ".gif", "webp", ".webp", "heic", ".heic", "tiff", ".tiff", "tif", ".tif", "bmp", ".bmp":
                return .texture
            case "blend", "mix", "switch", "select", "router", "cue", "timeline", "group":
                return .composite
            default:
                return .data
            }
        }
    }

    /// Full multi-surface studio palette (1A 4-tier depth + 1B Inspector section bands +
    /// 2A/2B semantic node colours + 4A dual-tone accents).
    public struct Palette: Sendable, Equatable {
        public var chassis: RGBColor
        public var surface: RGBColor
        public var panel: RGBColor
        public var raised: RGBColor
        public var control: RGBColor
        public var line: RGBColor
        public var text: RGBColor
        public var dim: RGBColor
        public var faint: RGBColor
        public var accent: RGBColor
        public var secondaryAccent: RGBColor
        public var bandInputs: RGBColor
        public var bandShader: RGBColor
        public var bandDrawing: RGBColor
        public var bandHistory: RGBColor
        public var catShader: RGBColor
        public var catVideo: RGBColor
        public var catImage: RGBColor
        public var catAudio: RGBColor
        public var catLiveIO: RGBColor
        public var catTerminal: RGBColor
        public var catCode: RGBColor
        public var catDocument: RGBColor
        public var isDark: Bool

        public func categoryColor(for kind: String) -> RGBColor {
            switch kind.lowercased() {
            case "shader", "fs", ".fs", "metal", ".metal", "glsl", ".glsl", "frag", ".frag", "vert", ".vert", "vs", ".vs", "mix", "group":
                return catShader
            case "video", "mov", ".mov", "mp4", ".mp4", "m4v", ".m4v", "clip", "vision", "surface":
                return catVideo
            case "image", "png", ".png", "jpg", ".jpg", "jpeg", ".jpeg", "gif", ".gif", "webp", ".webp", "heic", ".heic", "tiff", ".tiff", "tif", ".tif", "bmp", ".bmp":
                return catImage
            case "audio", "wav", ".wav", "mp3", ".mp3", "aiff", ".aiff", "aif", ".aif", "m4a", ".m4a", "flac", ".flac", "aac", ".aac", "caf", ".caf",
                 "lfo", "envelope", "sequencer", "math", "map", "counter", "compare", "gate", "sample-hold", "delay", "smooth", "trigger", "clock", "spread", "pd":
                return catAudio
            case "app", "camera-in", "syphon-in", "syphon-out", "ndi-in", "ndi-out", "osc-out", "midi-out", "dmx", "output", "cue", "timeline":
                return catLiveIO
            case "terminal":
                return catTerminal
            case "code":
                return catCode
            case "data-table", "http":
                return catDocument
            default:
                return catDocument
            }
        }

        public func patchbayCategoryColor(for category: PatchbayNodeCategory) -> RGBColor {
            switch category {
            case .io:        return RGBColor(hex: isDark ? "#FF8C00" : "#EA580C")!
            case .sensors:   return RGBColor(hex: isDark ? "#00FFFF" : "#0891B2")!
            case .ai:        return catCode // Electric Lime (#A3E635 dark / #65A30D light)
            case .data:      return RGBColor(hex: isDark ? "#FFD700" : "#B45309")!
            case .control:   return RGBColor(hex: isDark ? "#00FA9A" : "#059669")!
            case .audio:     return RGBColor(hex: isDark ? "#B026FF" : "#9333EA")!
            case .spatial:   return RGBColor(hex: isDark ? "#20B2AA" : "#0F766E")!
            case .texture:   return RGBColor(hex: isDark ? "#1E90FF" : "#0284C7")!
            case .composite: return RGBColor(hex: isDark ? "#FF1493" : "#DB2777")!
            }
        }

        public func patchbayCategoryColor(forKind kind: String) -> RGBColor {
            patchbayCategoryColor(for: PatchbayNodeCategory.category(forKind: kind))
        }
    }

    /// This theme's colours. `system` is Light or Dark depending on macOS; `custom` has none.
    public func colors(darkMode: Bool) -> Colors? {
        switch self {
        case .krama: return Colors("#F3F2EC", "#090907", "#FB083E")    // Krama Signature (obsidian + logo spectrum)
        case .system: return (darkMode ? Theme.dark : Theme.light).colors(darkMode: darkMode)
        case .dark: return Colors("#E6ECF5", "#0E1217", "#4D8EFF")     // Studio Carbon
        case .light: return Colors("#1A1D24", "#F7F8FA", "#B6D4FE")    // Daylight Paper
        case .minimal: return Colors("#F4F4F6", "#101014", "#FF6B2B")  // Monolith Pro (high-contrast dark + orange)
        case .y2k: return Colors("#BDF6FF", "#0A102B", "#FF36C7")      // Cyber-Deck (midnight indigo, ice cyan, hot magenta)
        case .retro: return Colors("#33FF66", "#050A05", "#1E5C2B")    // Retro CRT Instrument (phosphor green + warm amber studio accents)
        case .custom: return nil
        }
    }

    /// Resolved 4-tier multi-surface palette for a theme and active terminal colours.
    public func palette(terminal: KramaConfig.Terminal, darkMode: Bool) -> Palette {
        let resolved: Theme = (self == .system) ? (darkMode ? .dark : .light) : self
        let fg = terminal.foreground
        let bg = terminal.background
        let dark = bg.isDark

        let baseCatShader = RGBColor(hex: dark ? "#C084FC" : "#9333EA")!
        let baseCatVideo = RGBColor(hex: dark ? "#38BDF8" : "#0284C7")!
        let baseCatImage = RGBColor(hex: dark ? "#F472B6" : "#DB2777")!
        let baseCatAudio = RGBColor(hex: dark ? "#34D399" : "#059669")!
        let baseCatLiveIO = RGBColor(hex: dark ? "#FB7185" : "#EA580C")!
        let baseCatTerminal = RGBColor(hex: dark ? "#2DD4BF" : "#0D9488")!
        let baseCatCode = RGBColor(hex: dark ? "#A3E635" : "#65A30D")!
        let baseCatDocument = RGBColor(hex: dark ? "#E5C07B" : "#B45309")!

        switch resolved {
        case .krama:
            return Palette(
                chassis: RGBColor(hex: "#050504")!,
                surface: bg,
                panel: RGBColor(hex: "#131310")!,
                raised: RGBColor(hex: "#1C1C17")!,
                control: RGBColor(hex: "#0D0D0A")!,
                line: RGBColor(hex: "#2D2D25")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.36),
                faint: fg.mixed(with: bg, 0.58),
                accent: RGBColor(hex: "#FB083E")!,          // 1. Neon red
                secondaryAccent: RGBColor(hex: "#08FCFA")!, // 8. Cyan
                bandInputs: RGBColor(hex: "#241411")!,
                bandShader: RGBColor(hex: "#20131F")!,
                bandDrawing: RGBColor(hex: "#0C1F1F")!,
                bandHistory: RGBColor(hex: "#1E1A0E")!,
                catShader: RGBColor(hex: "#B153A1")!,       // 9. Violet
                catVideo: RGBColor(hex: "#45E7A4")!,        // 7. Mint
                catImage: RGBColor(hex: "#EF107D")!,        // 10. Magenta
                catAudio: RGBColor(hex: "#2FFB2A")!,        // 6. Neon green
                catLiveIO: RGBColor(hex: "#DE3B2F")!,       // 2. Red-orange
                catTerminal: RGBColor(hex: "#E26521")!,     // 3. Orange
                catCode: RGBColor(hex: "#7CD420")!,         // 5. Lime
                catDocument: RGBColor(hex: "#CB960A")!,     // 4. Amber
                isDark: true
            )
        case .dark:
            return Palette(
                chassis: RGBColor(hex: "#080A0E")!,
                surface: bg,
                panel: RGBColor(hex: "#161B24")!,
                raised: RGBColor(hex: "#1F2633")!,
                control: RGBColor(hex: "#0C1017")!,
                line: RGBColor(hex: "#2B3446")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.36),
                faint: fg.mixed(with: bg, 0.58),
                accent: RGBColor(hex: "#4D8EFF")!,
                secondaryAccent: RGBColor(hex: "#818CF8")!,
                bandInputs: RGBColor(hex: "#282018")!,
                bandShader: RGBColor(hex: "#241A35")!,
                bandDrawing: RGBColor(hex: "#18273B")!,
                bandHistory: RGBColor(hex: "#1E2533")!,
                catShader: baseCatShader,
                catVideo: baseCatVideo,
                catImage: baseCatImage,
                catAudio: baseCatAudio,
                catLiveIO: baseCatLiveIO,
                catTerminal: baseCatTerminal,
                catCode: baseCatCode,
                catDocument: baseCatDocument,
                isDark: true
            )
        case .light:
            return Palette(
                chassis: RGBColor(hex: "#DCE1EA")!,
                surface: bg,
                panel: RGBColor(hex: "#EEF1F6")!,
                raised: RGBColor(hex: "#E4E8F0")!,
                control: RGBColor(hex: "#FFFFFF")!,
                line: RGBColor(hex: "#C5CEDB")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.38),
                faint: fg.mixed(with: bg, 0.58),
                accent: RGBColor(hex: "#2563EB")!,
                secondaryAccent: RGBColor(hex: "#4F46E5")!,
                bandInputs: RGBColor(hex: "#F3EADB")!,
                bandShader: RGBColor(hex: "#EBE4F7")!,
                bandDrawing: RGBColor(hex: "#DFEAFA")!,
                bandHistory: RGBColor(hex: "#E3E7F0")!,
                catShader: baseCatShader,
                catVideo: baseCatVideo,
                catImage: baseCatImage,
                catAudio: baseCatAudio,
                catLiveIO: baseCatLiveIO,
                catTerminal: baseCatTerminal,
                catCode: baseCatCode,
                catDocument: baseCatDocument,
                isDark: false
            )
        case .minimal:
            return Palette(
                chassis: RGBColor(hex: "#09090B")!,
                surface: bg,
                panel: RGBColor(hex: "#16161B")!,
                raised: RGBColor(hex: "#212128")!,
                control: RGBColor(hex: "#0C0C10")!,
                line: RGBColor(hex: "#30303B")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.36),
                faint: fg.mixed(with: bg, 0.58),
                accent: RGBColor(hex: "#FF6B2B")!,
                secondaryAccent: RGBColor(hex: "#F59E0B")!,
                bandInputs: RGBColor(hex: "#1F1E24")!,
                bandShader: RGBColor(hex: "#241E1D")!,
                bandDrawing: RGBColor(hex: "#1D1E24")!,
                bandHistory: RGBColor(hex: "#1C1C22")!,
                catShader: RGBColor(hex: "#B48EFB")!,
                catVideo: RGBColor(hex: "#56B6F7")!,
                catImage: RGBColor(hex: "#F472B6")!,
                catAudio: RGBColor(hex: "#34D399")!,
                catLiveIO: RGBColor(hex: "#F43F5E")!,
                catTerminal: RGBColor(hex: "#2DD4BF")!,
                catCode: RGBColor(hex: "#A3E635")!,
                catDocument: RGBColor(hex: "#D4D4D8")!,
                isDark: true
            )
        case .y2k:
            return Palette(
                chassis: RGBColor(hex: "#06091A")!,
                surface: bg,
                panel: RGBColor(hex: "#11193D")!,
                raised: RGBColor(hex: "#1B2659")!,
                control: RGBColor(hex: "#080E26")!,
                line: RGBColor(hex: "#2B3C80")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.36),
                faint: fg.mixed(with: bg, 0.58),
                accent: RGBColor(hex: "#00F0FF")!,
                secondaryAccent: RGBColor(hex: "#FF36C7")!,
                bandInputs: RGBColor(hex: "#112D4F")!,
                bandShader: RGBColor(hex: "#381854")!,
                bandDrawing: RGBColor(hex: "#192659")!,
                bandHistory: RGBColor(hex: "#221D4A")!,
                catShader: RGBColor(hex: "#B968FF")!,
                catVideo: RGBColor(hex: "#38BDF8")!,
                catImage: RGBColor(hex: "#F472B6")!,
                catAudio: RGBColor(hex: "#39FF9E")!,
                catLiveIO: RGBColor(hex: "#FF7B39")!,
                catTerminal: RGBColor(hex: "#2DD4BF")!,
                catCode: RGBColor(hex: "#A3FF12")!,
                catDocument: RGBColor(hex: "#FFE066")!,
                isDark: true
            )
        case .retro:
            return Palette(
                chassis: RGBColor(hex: "#030604")!,
                surface: bg,
                panel: RGBColor(hex: "#0E1711")!,
                raised: RGBColor(hex: "#16241B")!,
                control: RGBColor(hex: "#060D08")!,
                line: RGBColor(hex: "#253D2D")!,
                text: fg,
                dim: fg.mixed(with: bg, 0.34),
                faint: fg.mixed(with: bg, 0.56),
                accent: RGBColor(hex: "#33FF66")!,
                secondaryAccent: RGBColor(hex: "#FFB000")!,
                bandInputs: RGBColor(hex: "#18291C")!,
                bandShader: RGBColor(hex: "#2E2311")!,
                bandDrawing: RGBColor(hex: "#13261A")!,
                bandHistory: RGBColor(hex: "#241E12")!,
                catShader: RGBColor(hex: "#C084FC")!,
                catVideo: RGBColor(hex: "#4CC9F0")!,
                catImage: RGBColor(hex: "#FF6B9D")!,
                catAudio: RGBColor(hex: "#22C55E")!,
                catLiveIO: RGBColor(hex: "#FF595E")!,
                catTerminal: RGBColor(hex: "#00D2B8")!,
                catCode: RGBColor(hex: "#AACC00")!,
                catDocument: RGBColor(hex: "#E9C46A")!,
                isDark: true
            )
        case .system, .custom:
            let sel = terminal.selection
            let grey = max(sel.r, sel.g, sel.b) - min(sel.r, sel.g, sel.b) < 0.08
            let accent = grey ? (dark ? fg : RGBColor(hex: "#2563EB")!) : sel.mixed(with: fg, dark ? 0.35 : 0.0)
            let secondary = baseCatShader
            let chassis = dark ? bg.mixed(with: RGBColor(hex: "#000000")!, 0.45) : bg.mixed(with: fg, 0.10)
            let panel = bg.mixed(with: fg, dark ? 0.07 : 0.05)
            let raised = bg.mixed(with: fg, dark ? 0.13 : 0.09)
            let control = chassis
            let line = bg.mixed(with: fg, dark ? 0.22 : 0.18)
            return Palette(
                chassis: chassis,
                surface: bg,
                panel: panel,
                raised: raised,
                control: control,
                line: line,
                text: fg,
                dim: fg.mixed(with: bg, 0.38),
                faint: fg.mixed(with: bg, 0.58),
                accent: accent,
                secondaryAccent: secondary,
                bandInputs: raised.mixed(with: baseCatLiveIO, 0.12),
                bandShader: raised.mixed(with: baseCatShader, 0.16),
                bandDrawing: raised.mixed(with: accent, 0.12),
                bandHistory: raised,
                catShader: baseCatShader,
                catVideo: baseCatVideo,
                catImage: baseCatImage,
                catAudio: baseCatAudio,
                catLiveIO: baseCatLiveIO,
                catTerminal: baseCatTerminal,
                catCode: baseCatCode,
                catDocument: baseCatDocument,
                isDark: dark
            )
        }
    }
}
