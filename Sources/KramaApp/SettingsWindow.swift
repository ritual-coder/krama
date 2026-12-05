import AppKit
import KramaCore
import KramaRender
import SwiftUI

/// True when macOS is in dark mode right now.
@MainActor func macOSIsDark() -> Bool {
    NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

/// What the settings window edits. Every change is handed to `onChange`, which applies it to
/// the canvas and saves the config file.
@MainActor @Observable
final class SettingsModel {
    var config: KramaConfig {
        didSet { if config != oldValue { onChange?(config) } }
    }
    var status = ""
    /// What OSC is doing, or why its port could not open.
    var oscStatus = ""
    /// Phase 10 live connections & MCP host telemetry.
    var oscQueryStatus = ""
    var mqttStatus = "Disconnected"
    var mqttTopics: [String] = []
    var serialPorts: [String] = []
    var serialConnected: [String] = []
    var mcpHostedServers: [String] = []
    var runtimeStatuses: [String] = []
    var activeBridges: [String] = []
    /// Live connected MIDI device names and recently moved addresses.
    var midiDevices: [String] = []
    var midiMoved: [String] = []
    /// Live connected gamepad names and recently moved controls.
    var gamepadDevices: [String] = []
    var gamepadMoved: [String] = []
    /// Live video-sharing and capture status (Phase 5).
    var syphonServers: [String] = []
    var ndiAvailable = false
    var ndiStatus = "NDI runtime not installed"
    var screenCaptureGranted = false
    var displays: [DisplayInfo] = []
    var ghosttyThemes: [String] = GhosttyThemeEngine.availableThemes()
    var updateStatus: String = ""
    var isCheckingUpdates = false
    var selectedSection: SettingsSection = .general
    let path: String
    @ObservationIgnored var onChange: ((KramaConfig) -> Void)?
    /// Types the config file's path into Krama's terminal.
    @ObservationIgnored var onTypePath: (() -> Void)?
    @ObservationIgnored var onReindexVault: (() -> Void)?
    @ObservationIgnored var onCheckForUpdates: (() -> Void)?

    init(config: KramaConfig, path: String) {
        self.config = config
        self.path = path
    }

    func choose(_ theme: Theme) { config = config.withTheme(theme, darkMode: macOSIsDark()) }
}

/// The sections in the settings sidebar.
enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general, appearance, audio, showDeck, outputMapping, stage3d, connections, agents, performance
    var id: Self { self }
    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .audio: "Audio & Clock"
        case .showDeck: "Show & Deck"
        case .outputMapping: "Output & Mapping"
        case .stage3d: "3D Stage"
        case .connections: "Connections"
        case .agents: "Agents"
        case .performance: "Performance"
        }
    }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .audio: "waveform"
        case .showDeck: "play.square.stack"
        case .outputMapping: "display.2"
        case .stage3d: "cube.transparent"
        case .connections: "antenna.radiowaves.left.and.right"
        case .agents: "cpu"
        case .performance: "speedometer"
        }
    }
}

struct SettingsView: View {
    @Bindable var model: SettingsModel
    let fonts: [String]
    /// Settings follow the theme and chrome options being chosen, so changes show at once.
    private var ui: UIColors {
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return UIColors(model.config, darkMode: dark)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsSection.allCases) { item in
                    Button { model.selectedSection = item } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.icon).frame(width: 16)
                            Text(item.title)
                            Spacer()
                        }
                        .font(.system(size: 12, weight: model.selectedSection == item ? .medium : .regular))
                        .foregroundStyle(model.selectedSection == item ? ui.accent : ui.dim)
                        .padding(.vertical, 6).padding(.horizontal, 12)
                        .background(model.selectedSection == item ? ui.raised : .clear)
                        .overlay(alignment: .leading) { Rectangle().fill(model.selectedSection == item ? ui.accent : .clear).frame(width: 3) }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(item.title) settings")
                    .accessibilityAddTraits(model.selectedSection == item ? .isSelected : [])
                }
                Spacer()
            }
            .padding(.top, 40)  // under the window's buttons
            .frame(width: 170)
            .background(ui.chassis)
            Rectangle().fill(ui.line).frame(width: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch model.selectedSection {
                    case .general: GeneralPane(model: model)
                    case .appearance: AppearancePane(model: model, fonts: fonts)
                    case .audio: AudioClockPane(model: model)
                    case .showDeck: ShowDeckPane(model: model)
                    case .outputMapping: OutputMappingPane(model: model)
                    case .stage3d: Stage3DPane(model: model)
                    case .connections: ConnectionsPane(model: model)
                    case .agents: AgentsPane(model: model)
                    case .performance: PerformancePane(model: model)
                    }
                    SettingsFooter(model: model)
                }
                .padding(.horizontal, 24).padding(.top, 40).padding(.bottom, 20)
            }
            .background(ui.panel)
        }
        .foregroundStyle(ui.text)
        .tint(ui.accent)
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
        .frame(width: 760, height: 640)
    }

    /// Installed fixed-width font families (terminals need every character the same width),
    /// plus the current one even if it is not detected as fixed-width.
    static func monospacedFamilies(including current: String) -> [String] {
        let manager = NSFontManager.shared
        var families = manager.availableFontFamilies.filter { family in
            guard !family.hasPrefix("."),
                  let postScriptName = manager.availableMembers(ofFontFamily: family)?.first?.first as? String,
                  let font = NSFont(name: postScriptName, size: 12) else { return false }
            return font.isFixedPitch
        }
        if !families.contains(current) { families.append(current) }
        return families.sorted()
    }
}

private struct AppearancePane: View {
    @Bindable var model: SettingsModel
    let fonts: [String]
    @Environment(\.ui) private var ui

    var body: some View {
        SettingsGroup(title: "Theme", note: model.config.theme == .custom
                      ? "Custom: your own colours. Pick a theme to replace them."
                      : "A theme sets the 4-tier surfaces, dual accents, semantic category colours and terminal palette. System follows your Mac's light or dark mode.") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                ForEach(Theme.choices, id: \.self) { theme in
                    ThemeCard(theme: theme, selected: model.config.theme == theme) { model.choose(theme) }
                }
            }
            HStack(spacing: 8) {
                Button("Import Ghostty Theme…") { importGhosttyThemeFile() }
                    .font(.system(size: 11, weight: .medium))
                let ghosttyNames = model.ghosttyThemes
                if !ghosttyNames.isEmpty {
                    Menu("From Ghostty (\(ghosttyNames.count))") {
                        ForEach(ghosttyNames.prefix(80), id: \.self) { name in
                            Button(name) {
                                if let loaded = try? GhosttyThemeEngine.load(name) {
                                    var next = model.config
                                    next.theme = .custom
                                    next.terminal = loaded.applied(to: next.terminal)
                                    model.config = next
                                    model.status = "Imported Ghostty theme '\(loaded.name)'"
                                }
                            }
                        }
                    }
                    .font(.system(size: 11))
                }
            }
            .padding(.top, 4)
        }
        SettingsGroup(title: "Studio Chrome", note: "Header Bars give every tile a technical header strip with full semantic borders; Floating Pills keep tiles edge-to-edge over deep chassis gutters.") {
            InlineChooser(
                label: "Pane framing",
                options: [
                    (KramaConfig.PaneChromeStyle.header.rawValue, "Header Bars"),
                    (KramaConfig.PaneChromeStyle.pills.rawValue, "Floating Pills"),
                ],
                selected: model.config.paneStyle.rawValue
            ) { raw in
                if let style = KramaConfig.PaneChromeStyle(rawValue: raw) { model.config.paneStyle = style }
            }
            InlineChooser(
                label: "Node category colours",
                options: [
                    (KramaConfig.NodeColorMode.full.rawValue, "Full Studio"),
                    (KramaConfig.NodeColorMode.dots.rawValue, "Subtle Dots"),
                ],
                selected: model.config.nodeColorMode.rawValue
            ) { raw in
                if let mode = KramaConfig.NodeColorMode(rawValue: raw) { model.config.nodeColorMode = mode }
            }
            ToggleRow("Compact mode (symbols only)", isOn: model.config.compactMode) {
                model.config.compactMode.toggle()
            }
        }
        SettingsGroup(title: "Terminal") {
            InlineChooser(label: "Font", options: fonts.map { ($0, $0) }, selected: model.config.terminal.fontFamily) {
                model.config.terminal.fontFamily = $0
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Size")
                    Spacer()
                    NumberBox(value: model.config.terminal.fontSize, range: 6...96, width: 48) { model.config.terminal.fontSize = $0.rounded() }
                    Text("pt").foregroundStyle(ui.dim)
                }
                ThinSlider(value: model.config.terminal.fontSize, range: 6...96) { v, _ in model.config.terminal.fontSize = v.rounded() }
                    .accessibilityLabel("Size")
            }
            colorRow("Text colour", \.foreground)
            colorRow("Background", \.background)
            colorRow("Selection", \.selection)
        }
        SettingsGroup(title: "Code overlay", note: "On: a shader's running picture shows behind its code in the editor pane; dimming helps bright visuals stay readable.") {
            ToggleRow("Code over its shader", isOn: model.config.codeOverShader) { model.config.codeOverShader.toggle() }
            SliderRow("Over-shader background dim", value: model.config.codeOverShaderDim, range: 0.0...0.9,
                      readout: "\(Int((model.config.codeOverShaderDim * 100).rounded()))%") {
                model.config.codeOverShaderDim = ($0 * 20).rounded() / 20
            }
        }
    }

    private func colorRow(_ title: String, _ key: WritableKeyPath<KramaConfig.Terminal, KramaCore.RGBColor>) -> some View {
        HStack {
            Text(title)
            Spacer()
            ColorPicker("", selection: color(key), supportsOpacity: false).labelsHidden()
        }
    }

    /// A colour setting as SwiftUI sees it, converted through sRGB both ways. Picking a
    /// colour by hand makes the theme Custom.
    private func color(_ key: WritableKeyPath<KramaConfig.Terminal, KramaCore.RGBColor>) -> Binding<Color> {
        Binding(
            get: { Color(model.config.terminal[keyPath: key]) },
            set: { new in
                guard let c = NSColor(new).usingColorSpace(.sRGB) else { return }
                let picked = KramaCore.RGBColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
                guard picked.hex != model.config.terminal[keyPath: key].hex else { return }  // rounding noise is not a change
                var config = model.config
                config.terminal[keyPath: key] = picked
                config.theme = .custom
                model.config = config
            })
    }

    private func importGhosttyThemeFile() {
        let panel = NSOpenPanel()
        panel.title = "Import Ghostty Theme or Config"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let loaded = try GhosttyThemeEngine.load(url.path)
            var next = model.config
            next.theme = .custom
            next.terminal = loaded.applied(to: next.terminal)
            model.config = next
            model.status = "Imported Ghostty theme '\(loaded.name)'"
        } catch {
            model.status = "Ghostty import failed: \(error)"
        }
    }
}

/// A clickable sample of a theme: its background with a prompt, a selection and a cursor.
private struct ThemeCard: View {
    let theme: Theme
    let selected: Bool
    let choose: () -> Void
    @Environment(\.ui) private var ui

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                ZStack {
                    if theme == .system {
                        // Half light, half dark.
                        HStack(spacing: 0) { sample(darkMode: false); sample(darkMode: true) }
                    } else {
                        sample(darkMode: true)
                    }
                }
                .frame(height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? ui.accent : ui.line, lineWidth: selected ? 2 : 1))
                Text(theme.title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? ui.accent : ui.dim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.title) theme")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sample(darkMode: Bool) -> some View {
        let colors = theme.colors(darkMode: darkMode)!
        let sampleConfig = KramaConfig().withTheme(theme, darkMode: darkMode)
        let pal = theme.palette(terminal: sampleConfig.terminal, darkMode: darkMode)
        return ZStack(alignment: .topLeading) {
            Color(pal.chassis)
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Circle().fill(Color(pal.catShader)).frame(width: 4, height: 4)
                    Circle().fill(Color(pal.catVideo)).frame(width: 4, height: 4)
                    Circle().fill(Color(pal.catAudio)).frame(width: 4, height: 4)
                    Spacer()
                    RoundedRectangle(cornerRadius: 1).fill(Color(pal.accent)).frame(width: 10, height: 3)
                    RoundedRectangle(cornerRadius: 1).fill(Color(pal.secondaryAccent)).frame(width: 6, height: 3)
                }
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(Color(pal.raised))
                .overlay(alignment: .bottom) { Rectangle().fill(Color(pal.line)).frame(height: 1) }

                ZStack(alignment: .topLeading) {
                    Color(pal.surface)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("$ krm ls").foregroundStyle(Color(colors.foreground))
                        HStack(spacing: 0) {
                            Text("clip").foregroundStyle(Color(colors.foreground)).background(Color(colors.selection))
                            Text(".mov ").foregroundStyle(Color(colors.foreground))
                            Rectangle().fill(Color(pal.accent)).frame(width: 5, height: 10)
                        }
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 5)
                }
            }
            .padding(3)
        }
    }
}

private extension Color {
    init(_ c: KramaCore.RGBColor) { self.init(.sRGB, red: c.r, green: c.g, blue: c.b) }
}

/// Workspace layout, pane splitting, code editor and file-drop behaviour.
private struct GeneralPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsGroup(title: "Layout", note: model.config.studioLayout
                      ? "On: a toolbar along the top, the panes list and search on the left, the inspector on the right. Krama opens this way."
                      : "Off: just the panes; open the side panels with Cmd+Shift+F and Cmd+I.") {
            ToggleRow("Studio layout", isOn: model.config.studioLayout) { model.config.studioLayout.toggle() }
            ToggleRow("Reopen last show manifest on launch", isOn: model.config.reopenLastWorkspace) {
                model.config.reopenLastWorkspace.toggle()
            }
        }
        SettingsGroup(title: "Panes & History", note: model.config.resizableSplits
                      ? "Drag the line between two panes, or the edge of the search panel or inspector. Double-click resets. Chrome-on-hover hides labels on idle panes."
                      : "Off: every split stays at half and the side panels keep their normal width.") {
            ToggleRow("Drag dividers to resize panes and side panels", isOn: model.config.resizableSplits) {
                model.config.resizableSplits.toggle()
            }
            ToggleRow("Show pane chrome only on hover", isOn: model.config.hoverChromeOnly) {
                model.config.hoverChromeOnly.toggle()
            }
            ToggleRow("Confirm before quitting with unsaved work or active output", isOn: model.config.confirmCloseLastPane) {
                model.config.confirmCloseLastPane.toggle()
            }
            ToggleRow("Floating Moodboard: Always on top (over Work & Patchbay)", isOn: model.config.boardAlwaysOnTop) {
                model.config.boardAlwaysOnTop.toggle()
            }
            ToggleRow("Floating Moodboard: Borderless (hide titlebar chrome)", isOn: model.config.boardBorderless) {
                model.config.boardBorderless.toggle()
            }
            ToggleRow("Main window: Always on top", isOn: model.config.windowAlwaysOnTop) {
                model.config.windowAlwaysOnTop.toggle()
            }
            ToggleRow("Main window: Borderless", isOn: model.config.windowBorderless) {
                model.config.windowBorderless.toggle()
            }
            InlineChooser(label: "Project asset storage",
                          options: [("link", "Link Paths (Light)"), ("embed", "Embed in File (Portable)")],
                          selected: model.config.boardAssetMode) {
                model.config.boardAssetMode = $0
            }
            HStack {
                Text("History snapshot limit")
                Spacer()
                NumberBox(value: Double(model.config.historyLimit),
                          range: Double(KramaConfig.historyLimits.lowerBound)...Double(KramaConfig.historyLimits.upperBound),
                          width: 64) {
                    model.config.historyLimit = Int($0.rounded())
                }
            }
        }
        SettingsGroup(title: "Media Defaults", note: "Default resize framing and loop state for newly opened images, videos, and clips.") {
            InlineChooser(label: "Default media fit",
                          options: [("contain", "Contain"), ("fill", "Fill"), ("actual", "Actual Size"), ("stretch", "Stretch")],
                          selected: model.config.defaultMediaFit) {
                model.config.defaultMediaFit = $0
            }
            ToggleRow("Loop new videos by default", isOn: model.config.videoLoopByDefault) {
                model.config.videoLoopByDefault.toggle()
            }
        }
        SettingsGroup(title: "Spotlight Search & Vault", note: "Spotlight searches your Mac; Vault indexes chosen folders under ~/Library/Application Support/Krama/ for instant search, live shader thumbnails, tags & BPM.") {
            ToggleRow("Open Spotlight Search in grid view", isOn: model.config.searchDefaultGrid) {
                model.config.searchDefaultGrid.toggle()
            }
            ForEach(model.config.vaultFolders, id: \.self) { folder in
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text((folder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Remove") {
                        model.config.vaultFolders.removeAll { $0 == folder }
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack(spacing: 8) {
                Button("Add Vault Folder…") {
                    let panel = NSOpenPanel()
                    panel.title = "Choose a Folder for Krama Vault"
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK {
                        for url in panel.urls {
                            let path = url.standardizedFileURL.path
                            if !model.config.vaultFolders.contains(path) {
                                model.config.vaultFolders.append(path)
                            }
                        }
                    }
                }
                Button("Reindex Vault") {
                    model.onReindexVault?()
                }
            }
        }
        SettingsGroup(title: "Code editor", note: "Auto-save writes changes after live compilation when unchanged on disk.") {
            ToggleRow("Save automatically after live compile", isOn: model.config.codeAutoSave) {
                model.config.codeAutoSave.toggle()
            }
            SliderRow("Live compile delay", value: model.config.codeCompileDelay, range: 0.05...2.0,
                      readout: String(format: "%.2f s", model.config.codeCompileDelay)) {
                model.config.codeCompileDelay = ($0 * 20).rounded() / 20
            }
            InlineChooser(label: "New shader default format",
                          options: [("fs", "ISF GLSL (.fs)"), ("metal", "Metal (.metal)")],
                          selected: model.config.codeDefaultFormat) {
                model.config.codeDefaultFormat = $0
            }
        }
        SettingsGroup(title: "Dropping a file on Krama", note: "Hold Option while dropping to do the other one.") {
            InlineChooser(label: "Dropping a file",
                          options: [(KramaConfig.DropAction.path.rawValue, "Types its path in the terminal"),
                                    (KramaConfig.DropAction.preview.rawValue, "Opens it as a preview")],
                          selected: model.config.dropAction.rawValue) {
                if let action = KramaConfig.DropAction(rawValue: $0) { model.config.dropAction = action }
            }
        }
        SettingsGroup(title: "Software Updates",
                      note: model.config.autoCheckUpdates
                      ? (model.config.autoInstallUpdates
                         ? "Checks GitHub Releases on launch and installs newer versions automatically."
                         : "Checks GitHub Releases on launch and opens a floating reminder window when a new version is available.")
                      : "Automatic update checks are off. You can still check manually anytime.") {
            ToggleRow("Automatically check for updates", isOn: model.config.autoCheckUpdates) {
                model.config.autoCheckUpdates.toggle()
            }
            ToggleRow("Automatically install updates", isOn: model.config.autoInstallUpdates) {
                model.config.autoInstallUpdates.toggle()
            }
            HStack(spacing: 10) {
                Button(model.isCheckingUpdates ? "Checking…" : "Check for Updates Now") {
                    model.onCheckForUpdates?()
                }
                .disabled(model.isCheckingUpdates)
                if !model.config.skippedUpdateVersion.isEmpty {
                    Button("Reset Skipped (v\(model.config.skippedUpdateVersion))") {
                        model.config.skippedUpdateVersion = ""
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }
                Spacer()
                Text(model.updateStatus.isEmpty ? "v\(KramaBrandAssets.versionString)" : model.updateStatus)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// AI agents working in Krama: defaults, safety and MCP integrations (KRAMA_SPEC.md Phase 4).
private struct AgentsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsGroup(title: "Default agent", note: "Used by Cmd+Shift+A, Cmd+Shift+K inline prompts, and `krm agent` when no name is given.") {
            InlineChooser(label: "Agent CLI",
                          options: [("claude", "Claude Code"), ("gemini", "Gemini CLI"), ("antigravity", "Antigravity")],
                          selected: model.config.agentsDefault) {
                model.config.agentsDefault = $0
            }
        }
        SettingsGroup(title: "Safety & Undo", note: "Snapshots before agent prompts let you restore state cleanly with krm revert or the Snapshot button.") {
            ToggleRow("Snapshot before agent edits", isOn: model.config.agentsAutoSnapshot) {
                model.config.agentsAutoSnapshot.toggle()
            }
            ToggleRow("Live events (krm events)", isOn: model.config.agentEvents) {
                model.config.agentEvents.toggle()
            }
            ToggleRow("Allow external side-effect commands", isOn: model.config.agentsAllowExternal) {
                model.config.agentsAllowExternal.toggle()
            }
        }
        LocalAISection(model: model)
        MCPServerSection(model: model)
        SettingsGroup(
            title: "MCP Host & Hermetic Runtimes",
            note: "Host external MCP servers via `krm mcp add`, `krm mcp import`, and `krm mcp export`. Pinned `uv` and `bun` runtimes live isolated in Application Support."
        ) {
            statusRow("Hosted servers", items: model.mcpHostedServers, empty: "None configured (`krm mcp add` or `krm mcp import`)")
            statusRow("Hermetic runtimes", items: model.runtimeStatuses, empty: "uv & bun download on first use")
        }
    }

    private func statusRow(_ label: String, items: [String], empty: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
            Spacer()
            Text(items.isEmpty ? empty : items.joined(separator: ", "))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Local AI (Phase 12) configuration: OpenAI-compatible local server endpoint,
/// discovered cached MLX / HuggingFace / CoreML models, and live server probe.
private struct LocalAISection: View {
    @Bindable var model: SettingsModel
    @State private var cachedModels: [LocalAIModelInfo] = LocalAIClient.scanCachedLocalModels()
    @State private var probeStatus: String = ""
    @State private var loadedModels: [LocalAIModelInfo] = []
    @State private var probing = false

    var body: some View {
        SettingsGroup(
            title: "Local AI (oMLX / Apple Silicon MLX / LM Studio / Ollama)",
            note: probeStatus.isEmpty
                ? "Powers MLXNode (VLM Caption) and AgentNode offline. Auto probes oMLX (:8000), LM Studio (:1234), MLX Server (:8080), and Ollama (:11434)."
                : probeStatus
        ) {
            HStack {
                Text("Endpoint")
                Spacer()
                TextField("auto", text: $model.config.localAIEndpoint)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            HStack(spacing: 6) {
                Text("Presets").foregroundStyle(.secondary)
                Spacer()
                ForEach([("Auto", "auto"), ("oMLX :8000", "http://127.0.0.1:8000/v1"), ("LM Studio", "http://127.0.0.1:1234/v1"), ("MLX :8080", "http://127.0.0.1:8080/v1"), ("Ollama", "http://127.0.0.1:11434/v1")], id: \.0) { label, url in
                    Button(label) { model.config.localAIEndpoint = url }
                        .controlSize(.small)
                }
            }
            HStack {
                Text("API Key")
                Spacer()
                SecureField("optional (e.g. oMLX key)", text: $model.config.localAIAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            HStack {
                Text("Default model")
                Spacer()
                TextField("auto", text: $model.config.localAIModel)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            if !cachedModels.isEmpty || !loadedModels.isEmpty {
                let serverChat = loadedModels.filter { !LocalAIClient.looksLikeEmbeddingModel($0.id) }
                HStack {
                    Text(serverChat.isEmpty ? "Detected cached models (\(cachedModels.count))" : "Loaded on server (\(serverChat.count))")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Menu("Pick model…") {
                        Button("Auto (active server model)") { model.config.localAIModel = "auto" }
                        if !serverChat.isEmpty {
                            Divider()
                            Section("Loaded on Server (Ready)") {
                                ForEach(serverChat) { m in
                                    Button("\(m.isVision ? "[VLM] " : "")\(m.displayName)") {
                                        model.config.localAIModel = m.id
                                    }
                                }
                            }
                        }
                        if !cachedModels.isEmpty {
                            Divider()
                            Section("Cached on Disk") {
                                ForEach(Array(cachedModels.prefix(10))) { m in
                                    Button("\(m.isVision ? "[VLM] " : "")\(m.displayName)") {
                                        model.config.localAIModel = m.id
                                    }
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
            HStack {
                Text("Max tokens: \(model.config.localAIMaxTokens)")
                Spacer()
                Stepper("", value: $model.config.localAIMaxTokens, in: 64...8192, step: 64)
                    .labelsHidden()
                Button(probing ? "Probing…" : "Probe Local Server") {
                    probing = true
                    let ep = model.config.localAIEndpoint
                    let key = model.config.localAIAPIKey
                    Task {
                        let res = await LocalAIClient.probeServer(configuredEndpoint: ep, apiKey: key)
                        await MainActor.run {
                            probing = false
                            loadedModels = res.loadedModels
                            cachedModels = LocalAIClient.scanCachedLocalModels()
                            if res.reachable {
                                let names = res.loadedModels.prefix(3).map(\.id).joined(separator: ", ")
                                probeStatus = "Connected to \(res.serverLabel) (\(res.endpoint)) — \(res.loadedModels.count) model(s): \(names.isEmpty ? "ready" : names)"
                            } else {
                                probeStatus = "Offline — \(res.error ?? "no local server found"). \(cachedModels.count) cached MLX/HF model(s) on disk."
                            }
                        }
                    }
                }
                .disabled(probing)
            }
        }
        .onAppear {
            guard loadedModels.isEmpty, !probing else { return }
            let ep = model.config.localAIEndpoint
            let key = model.config.localAIAPIKey
            Task {
                let res = await LocalAIClient.probeServer(configuredEndpoint: ep, apiKey: key)
                await MainActor.run {
                    loadedModels = res.loadedModels
                    if res.reachable && probeStatus.isEmpty {
                        let names = res.loadedModels.filter { !LocalAIClient.looksLikeEmbeddingModel($0.id) }.prefix(3).map(\.id).joined(separator: ", ")
                        probeStatus = "Connected to \(res.serverLabel) (\(res.endpoint)) — \(names.isEmpty ? "ready" : names)"
                    }
                }
            }
        }
    }
}

/// Unified MCP Server control panel: Enable MCP Server checkbox, MCP Client dropdown
/// (Claude Desktop / Claude Code / Antigravity), Update Selected Client button with
/// Yes/No confirmation popup, and live Config File inspection beneath.
private struct MCPServerSection: View {
    @Bindable var model: SettingsModel
    @State private var configured = false
    @State private var fileExists = false
    @State private var busy = false
    @State private var statusNote = ""
    @State private var showSetupConfirm = false
    @Environment(\.ui) private var ui

    private static var home: String { ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory() }
    private static var krmFolder: URL? { Bundle.main.executableURL?.deletingLastPathComponent() }
    private static var krmPath: String {
        krmFolder?.appendingPathComponent("krm").path ?? "krm"
    }

    private var selectedTarget: MCPClientTarget {
        MCPClientTarget.find(model.config.mcpClient)
    }

    private var resolvedConfigPath: String {
        selectedTarget.resolvedPath(home: Self.home)
    }

    var body: some View {
        SettingsGroup(
            title: "MCP Server",
            note: statusNote.isEmpty
                ? "Expose Krama's live scene graph, shaders, 3D Stage, and parameters to external MCP clients over stdio (`krm mcp-stdio`)."
                : statusNote
        ) {
            // 1. Enable MCP Server checkbox
            HStack(spacing: 8) {
                Button {
                    model.config.mcpServerEnabled.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: model.config.mcpServerEnabled ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(model.config.mcpServerEnabled ? ui.accent : ui.dim)
                        Text("Enable MCP Server")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ui.text)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Enable MCP Server")

                Spacer()

                Text(model.config.mcpServerEnabled ? "ENABLED" : "DISABLED")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(model.config.mcpServerEnabled ? ui.accent : ui.dim)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((model.config.mcpServerEnabled ? ui.accent.opacity(0.14) : ui.control), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.config.mcpServerEnabled ? ui.accent.opacity(0.45) : ui.line, lineWidth: 1))
            }

            Divider().opacity(0.4)

            // 2. MCP Client dropdown + Update Selected Client button
            HStack(spacing: 10) {
                Text("MCP Client")
                    .font(.system(size: 12))
                    .foregroundStyle(ui.text)

                Menu {
                    ForEach(MCPClientTarget.all) { client in
                        Button {
                            model.config.mcpClient = client.id
                            statusNote = ""
                            refreshClientState()
                        } label: {
                            if client.id == selectedTarget.id {
                                Label(client.title, systemImage: "checkmark")
                            } else {
                                Text(client.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(selectedTarget.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ui.text)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(ui.dim)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(ui.control, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: true, vertical: false)

                Spacer()

                Button {
                    showSetupConfirm = true
                } label: {
                    Text(busy ? "Updating…" : "Update Selected Client")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(model.config.mcpServerEnabled ? ui.accent : ui.dim)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background((model.config.mcpServerEnabled ? ui.accent.opacity(0.14) : ui.control), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(model.config.mcpServerEnabled ? ui.accent : ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || !model.config.mcpServerEnabled)
                .help(model.config.mcpServerEnabled
                      ? "Write Krama's MCP server entry into \(selectedTarget.title)'s config file"
                      : "Enable MCP Server above to update client config")
            }

            // 3. Config file path & preview beneath the menu
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Config File")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(ui.dim)
                    Spacer()
                    Text(configured ? "Configured" : (fileExists ? "Not configured" : "File will be created"))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(configured ? Color(red: 0.30, green: 0.85, blue: 0.50) : ui.dim)
                    if fileExists {
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: resolvedConfigPath)])
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(ui.accent)
                    }
                    Button("Copy JSON") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MCPClientTarget.snippetJSON(krmPath: Self.krmPath), forType: .string)
                        statusNote = "Copied Krama MCP JSON snippet to clipboard."
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ui.accent)
                }

                Text("~/\(selectedTarget.configFile)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(ui.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))

                Text(MCPClientTarget.snippetJSON(krmPath: Self.krmPath))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(ui.chassis.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))
            }
            .padding(.top, 2)
        }
        .onAppear { refreshClientState() }
        .onChange(of: model.config.mcpClient) { _, _ in refreshClientState() }
        .alert("MCP Client Setup", isPresented: $showSetupConfirm) {
            Button("Yes") { updateSelectedClient() }
            Button("No", role: .cancel) {}
        } message: {
            Text("Update \(selectedTarget.title) to connect to Krama's MCP server?\n\nConfig file:\n~/\(selectedTarget.configFile)\n\nAny existing file will be backed up before updating.")
        }
    }

    private func refreshClientState() {
        let path = resolvedConfigPath
        fileExists = FileManager.default.fileExists(atPath: path)
        configured = selectedTarget.isConfigured(configData: FileManager.default.contents(atPath: path))
    }

    private func updateSelectedClient() {
        guard Self.krmFolder != nil else {
            statusNote = "Cannot locate krm binary next to Krama."
            return
        }
        let target = selectedTarget
        let path = resolvedConfigPath
        let krm = Self.krmPath
        let backupsDir = VaultStore.defaultSupportDirectory.appendingPathComponent("agent-backups", isDirectory: true)
        busy = true
        Task {
            let result: (ok: Bool, note: String) = await Task.detached {
                let fm = FileManager.default
                let url = URL(fileURLWithPath: path)
                let parent = url.deletingLastPathComponent()
                do {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let existing = fm.contents(atPath: path)
                    var backupPath: String?
                    if existing != nil {
                        try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
                        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                        let backupURL = backupsDir.appendingPathComponent("\(target.id)-\(stamp).json")
                        try fm.copyItem(at: url, to: backupURL)
                        backupPath = backupURL.path
                    }
                    if let cliCommand = target.cliUpdateCommand(krmPath: krm) {
                        let proc = Process()
                        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                        let pathPrefix = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
                        proc.arguments = ["-lc", pathPrefix + cliCommand]
                        let errPipe = Pipe()
                        proc.standardOutput = FileHandle.nullDevice
                        proc.standardError = errPipe
                        try proc.run()
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        proc.waitUntilExit()
                        let errText = String(decoding: errData, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard proc.terminationStatus == 0 else {
                            let detail = errText.isEmpty ? "exit \(proc.terminationStatus)" : errText
                            return (false, "Could not update \(target.title) via \(target.cliProgram ?? "CLI"): \(detail)")
                        }
                        if let backupPath {
                            return (true, "Updated \(target.title) via \(target.cliProgram ?? "CLI"). Backup saved to \(backupPath).")
                        }
                        return (true, "Updated \(target.title) via \(target.cliProgram ?? "CLI").")
                    }
                    let merged = try target.mergedConfigJSON(existingData: existing, krmPath: krm)
                    try merged.write(to: url, options: .atomic)
                    if let backupPath {
                        return (true, "Updated \(target.title). Previous config backed up to \(backupPath).")
                    }
                    return (true, "Created ~/\(target.configFile) for \(target.title).")
                } catch {
                    return (false, "Update failed: \(error.localizedDescription)")
                }
            }.value
            busy = false
            statusNote = result.note
            refreshClientState()
        }
    }
}

/// Audio reactivity, clock tempo and preview sound defaults.
private struct AudioClockPane: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    var body: some View {
        SettingsGroup(title: "Clock", note: "Starting tempo used by /time/clock/beat and /time/clock/bar signals. Changing this updates the current tempo immediately.") {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Default tempo")
                    Spacer()
                    NumberBox(value: model.config.defaultBPM, range: 20...300, width: 52) {
                        model.config.defaultBPM = $0.rounded()
                    }
                    Text("BPM").foregroundStyle(ui.dim)
                }
                ThinSlider(value: model.config.defaultBPM, range: 20...300) { v, _ in
                    model.config.defaultBPM = v.rounded()
                }
                .accessibilityLabel("Default tempo")
            }
        }
        SettingsGroup(title: "Audio reactivity", note: "Exponential smoothing and gain applied to /audio/... bus signals (0% = raw instantaneous level; 1.00× = unity gain).") {
            SliderRow("Signal smoothing", value: model.config.audioSmoothing, range: 0.0...0.95,
                      readout: "\(Int((model.config.audioSmoothing * 100).rounded()))%") {
                model.config.audioSmoothing = ($0 * 20).rounded() / 20
            }
            SliderRow("Signal input gain", value: model.config.audioGain, range: 0.25...4.0,
                      readout: String(format: "%.2f×", model.config.audioGain)) {
                model.config.audioGain = ($0 * 20).rounded() / 20
            }
        }
        SettingsGroup(title: "Preview panes", note: "New video and audio preview panes opened on the canvas start silent when checked.") {
            ToggleRow("Mute new previews by default", isOn: model.config.mutePreviewsByDefault) {
                model.config.mutePreviewsByDefault.toggle()
            }
        }
    }
}

/// Live performance defaults for Show Deck, Mix, Cue Stack, Control Surface, and Show Mode.
private struct ShowDeckPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsGroup(title: "Deck & Clips", note: "Defaults for newly created decks and dropped clips. Changing quantization or blind preview updates the active Show Deck.") {
            InlineChooser(
                label: "Default layers",
                options: KramaConfig.deckLayerChoices.map { (String($0), "\($0) Layers") },
                selected: String(model.config.deckLayers)
            ) { raw in
                if let n = Int(raw) { model.config.deckLayers = n }
            }
            InlineChooser(
                label: "Default columns",
                options: KramaConfig.deckColumnChoices.map { (String($0), "\($0) Columns") },
                selected: String(model.config.deckColumns)
            ) { raw in
                if let n = Int(raw) { model.config.deckColumns = n }
            }
            InlineChooser(
                label: "Default launch quantize",
                options: LaunchQuantization.allCases.map { ($0.rawValue, $0.label) },
                selected: model.config.deckDefaultQuantize
            ) {
                model.config.deckDefaultQuantize = $0
            }
            InlineChooser(
                label: "Default clip autopilot",
                options: ClipAutopilot.allCases.map { ($0.rawValue, $0.label) },
                selected: model.config.deckDefaultAutopilot
            ) {
                model.config.deckDefaultAutopilot = $0
            }
            ToggleRow("Beat sync new video clips by default", isOn: model.config.deckDefaultBeatSync) {
                model.config.deckDefaultBeatSync.toggle()
            }
            ToggleRow("Start Show Deck in blind preview", isOn: model.config.deckBlindPreview) {
                model.config.deckBlindPreview.toggle()
            }
        }
        SettingsGroup(title: "Mix & Transitions", note: "Defaults for new Mix compositors and A/B crossfade response curves.") {
            InlineChooser(
                label: "Default mix layers",
                options: KramaConfig.mixLayerChoices.map { (String($0), "\($0) Layers") },
                selected: String(model.config.mixDefaultLayers)
            ) { raw in
                if let n = Int(raw) { model.config.mixDefaultLayers = n }
            }
            InlineChooser(
                label: "Default blend mode",
                options: BlendMode.allCases.map { ($0.rawValue, $0.label) },
                selected: model.config.mixDefaultBlend
            ) {
                model.config.mixDefaultBlend = $0
            }
            InlineChooser(
                label: "Crossfader curve",
                options: [("linear", "Linear"), ("equal_power", "Equal Power"), ("cut", "Sharp Cut")],
                selected: model.config.mixCrossfaderCurve
            ) {
                model.config.mixCrossfaderCurve = $0
            }
        }
        SettingsGroup(title: "Cue Stack", note: "Fade duration and Spacebar triggering behavior for live cues.") {
            SliderRow("Default cue fade", value: model.config.cueDefaultFade, range: 0.0...10.0,
                      readout: String(format: "%.1f s", model.config.cueDefaultFade)) {
                model.config.cueDefaultFade = ($0 * 10).rounded() / 10
            }
            InlineChooser(
                label: "Space advances next cue",
                options: [("deck", "When Deck Focused"), ("always", "Always (Outside Text)"), ("show_mode", "In Show Mode")],
                selected: model.config.cueSpaceTrigger
            ) {
                model.config.cueSpaceTrigger = $0
            }
            ToggleRow("Confirm before deleting cues", isOn: model.config.cueConfirmDelete) {
                model.config.cueConfirmDelete.toggle()
            }
        }
        SettingsGroup(title: "Control Surface", note: "Default control scope and workspace persistence for pinned & presentation controls.") {
            InlineChooser(
                label: "Default scope",
                options: ControlSurfaceState.Scope.allCases.map { ($0.rawValue, $0.label) },
                selected: model.config.controlSurfaceDefaultScope
            ) {
                model.config.controlSurfaceDefaultScope = $0
            }
            ToggleRow("Remember pins & presentation panes per workspace", isOn: model.config.controlSurfaceRememberWorkspace) {
                model.config.controlSurfaceRememberWorkspace.toggle()
            }
        }
        SettingsGroup(title: "Show Mode & Kiosk", note: "Live show lock safeguards and automatic stall / external display recovery.") {
            ToggleRow("Require confirmation to unlock Show Mode", isOn: model.config.showModeConfirmUnlock) {
                model.config.showModeConfirmUnlock.toggle()
            }
            ToggleRow("Auto-recover stalled frames & closed outputs", isOn: model.config.showModeWatchdogRecover) {
                model.config.showModeWatchdogRecover.toggle()
            }
            SliderRow("Watchdog interval", value: model.config.showModeWatchdogSeconds, range: 1.0...30.0,
                      readout: String(format: "%.1f s", model.config.showModeWatchdogSeconds)) {
                model.config.showModeWatchdogSeconds = ($0 * 2).rounded() / 2
            }
        }
    }
}

/// External display output, GPU movie recording, and Phase 6.6 projection mapping defaults.
private struct OutputMappingPane: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    private var displayOptions: [(String, String)] {
        var opts: [(String, String)] = [("window", "Floating Window")]
        for d in model.displays {
            opts.append((String(d.index), "Display \(d.choiceLabel)"))
        }
        if !opts.contains(where: { $0.0 == model.config.outputDefaultTarget }) && !model.config.outputDefaultTarget.isEmpty {
            opts.append((model.config.outputDefaultTarget, "Display \(model.config.outputDefaultTarget)"))
        }
        return opts
    }

    var body: some View {
        SettingsGroup(title: "External Output", note: "Defaults when opening a new Output pane or pressing the toolbar Output button.") {
            InlineChooser(label: "Default output target", options: displayOptions, selected: model.config.outputDefaultTarget) {
                model.config.outputDefaultTarget = $0
            }
            InlineChooser(
                label: "External display framing",
                options: [("borderless", "Borderless Fullscreen"), ("windowed", "Windowed")],
                selected: model.config.outputDisplayMode
            ) {
                model.config.outputDisplayMode = $0
            }
            ToggleRow("Show test pattern on new Output panes", isOn: model.config.outputTestPattern) {
                model.config.outputTestPattern.toggle()
            }
            ToggleRow("Pause upstream nodes during Output blackout", isOn: model.config.outputPauseUpstreamOnBlackout) {
                model.config.outputPauseUpstreamOnBlackout.toggle()
            }
        }
        SettingsGroup(title: "Movie Recording", note: "Zero-copy GPU recording defaults used by toolbar REC and `krm record`.") {
            HStack(spacing: 8) {
                Text("Recordings folder")
                Spacer()
                Text(model.config.recordFolder.isEmpty ? "~/Movies" : model.config.recordFolder)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Choose…") { chooseRecordFolder() }
                    .buttonStyle(.plain)
                    .foregroundStyle(ui.accent)
                if !model.config.recordFolder.isEmpty {
                    Button("Default") { model.config.recordFolder = "" }
                        .buttonStyle(.plain)
                        .foregroundStyle(ui.dim)
                }
            }
            InlineChooser(
                label: "Default codec",
                options: [("prores", "ProRes 422 (.mov)"), ("prores4444", "ProRes 4444 (.mov)"), ("hevc", "HEVC (.mp4)"), ("h264", "H.264 (.mp4)")],
                selected: model.config.recordCodec
            ) {
                model.config.recordCodec = $0
            }
            InlineChooser(
                label: "Recording frame rate",
                options: [("0", "Match Canvas"), ("24", "24 FPS"), ("30", "30 FPS"), ("60", "60 FPS")],
                selected: String(model.config.recordFPS)
            ) { raw in
                if let fps = Int(raw) { model.config.recordFPS = fps }
            }
            InlineChooser(
                label: "Toolbar REC source",
                options: [("canvas", "Full Canvas"), ("focused", "Focused Node"), ("program", "Program Output")],
                selected: model.config.recordSource
            ) {
                model.config.recordSource = $0
            }
        }
        SettingsGroup(title: "Surface Warp & Mapping", note: "Defaults for newly created Phase 6.6 projection-mapping Surface panes and interactive handles.") {
            InlineChooser(
                label: "Default composition aspect",
                options: AspectTarget.allCases.map { ($0.rawValue, $0.label) },
                selected: model.config.surfaceDefaultAspect
            ) {
                model.config.surfaceDefaultAspect = $0
            }
            InlineChooser(
                label: "Default mesh grid",
                options: KramaConfig.surfaceMeshResolutions.map { (String($0), "\($0)×\($0)") },
                selected: String(model.config.surfaceMeshResolution)
            ) { raw in
                if let res = Int(raw) { model.config.surfaceMeshResolution = res }
            }
            SliderRow("Default edge-blend gamma", value: model.config.surfaceEdgeBlendGamma, range: 1.0...3.0,
                      readout: String(format: "%.2f", model.config.surfaceEdgeBlendGamma)) {
                model.config.surfaceEdgeBlendGamma = ($0 * 20).rounded() / 20
            }
            InlineChooser(
                label: "Warp mesh quality",
                options: [("8", "Low (8)"), ("16", "Medium (16)"), ("32", "High (32)")],
                selected: String(model.config.surfaceMeshSubdivisions)
            ) { raw in
                if let sub = Int(raw) { model.config.surfaceMeshSubdivisions = sub }
            }
            ToggleRow("Show calibration grid on new Surface panes", isOn: model.config.surfaceCalibrationGrid) {
                model.config.surfaceCalibrationGrid.toggle()
            }
            ToggleRow("Snap warp handles to 5% grid (or hold Shift)", isOn: model.config.surfaceSnapHandles) {
                model.config.surfaceSnapHandles.toggle()
            }
        }
    }

    private func chooseRecordFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if !model.config.recordFolder.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (model.config.recordFolder as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            model.config.recordFolder = url.path
        }
    }
}

/// Talking to other programs and controllers: OSC, MIDI and Gamepad.
private struct ConnectionsPane: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    var body: some View {
        SettingsGroup(title: "OSC", note: model.oscStatus) {
            portRow("Listen on port", \.oscInPort)
            portRow("Send to port", \.oscOutPort)
        }
        SettingsGroup(title: "OSCQuery", note: model.oscQueryStatus.isEmpty ? "Serves Krama's live parameter tree over HTTP/JSON for TouchDesigner, Chataigne, VDMX, and Max/MSP." : model.oscQueryStatus) {
            ToggleRow("Enable OSCQuery server", isOn: model.config.oscQueryEnabled) {
                model.config.oscQueryEnabled.toggle()
            }
            portRow("OSCQuery HTTP port", \.oscQueryPort)
        }
        SettingsGroup(title: "MQTT", note: "\(model.mqttStatus). Use `krm mqtt connect <host> [port]` and `krm mqtt subscribe <filter>` (supports `+` and `#` wildcards).") {
            statusRow("Subscribed topics", items: model.mqttTopics, empty: "None")
        }
        SettingsGroup(title: "Serial & Firmata", note: "Auto-detects /dev/cu.usbmodem* and /dev/cu.usbserial* (JSON, CSV, and Arduino Firmata). Use `krm serial connect`.") {
            statusRow("Detected ports", items: model.serialPorts, empty: "No USB serial devices found")
            statusRow("Connected", items: model.serialConnected, empty: "None")
        }
        SettingsGroup(title: "App Bridges", note: "Config-driven bridges compiled via MCP, OSCQuery, OpenAPI, or OSC (`krm bridge presets` / `krm bridge connect <name>`).") {
            statusRow("Available presets", items: model.activeBridges, empty: "TouchDesigner, Rhino 3D, Blender, Godot, Unreal, Unity, Figma")
        }
        SettingsGroup(title: "MIDI", note: "MIDI devices are discovered automatically; move a knob or fader while learning a parameter.") {
            statusRow("Connected devices", items: model.midiDevices, empty: "None detected")
            statusRow("Recently moved", items: model.midiMoved, empty: "Waiting for MIDI input")
        }
        SettingsGroup(title: "Gamepad", note: "Standard controllers mapped under /gamepad/<device>/<control>. Thumbstick deadzone ignores tiny drift near center.") {
            SliderRow("Thumbstick deadzone", value: model.config.gamepadDeadzone, range: 0.0...0.4,
                      readout: "\(Int((model.config.gamepadDeadzone * 100).rounded()))%") {
                model.config.gamepadDeadzone = ($0 * 100).rounded() / 100
            }
            statusRow("Connected controllers", items: model.gamepadDevices, empty: "None connected")
            statusRow("Recently moved", items: model.gamepadMoved, empty: "Waiting for controller input")
        }
        SettingsGroup(title: "Syphon", note: "Share textures with zero copy between Metal/OpenGL apps on this Mac.") {
            textRow("Server name prefix", placeholder: "Krama", text: $model.config.syphonServerPrefix, width: 140)
            ToggleRow("Auto-publish new visual panes", isOn: model.config.syphonAutoPublish) {
                model.config.syphonAutoPublish.toggle()
            }
            statusRow("Available servers", items: model.syphonServers, empty: "No active Syphon servers")
        }
        SettingsGroup(title: "NDI", note: model.ndiStatus) {
            textRow("Custom libndi.dylib path", placeholder: "/usr/local/lib/libndi.dylib", text: $model.config.ndiRuntimePath, width: 210)
            if !model.ndiAvailable {
                HStack {
                    Text("Network NDI streams require NDI Runtime.")
                        .foregroundStyle(ui.dim)
                    Spacer()
                    Button("Get NDI Tools…") {
                        if let url = URL(string: "https://ndi.video/tools/") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ui.accent)
                }
            }
        }
        SettingsGroup(title: "Live Window Capture", note: "ScreenCaptureKit captures other macOS apps as zero-copy GPU textures.") {
            SliderRow("Default capture FPS", value: Double(model.config.captureFPS), range: 5...120,
                      readout: "\(model.config.captureFPS) FPS") {
                model.config.captureFPS = Int($0.rounded())
            }
            ToggleRow("Include mouse cursor in capture", isOn: model.config.captureShowCursor) {
                model.config.captureShowCursor.toggle()
            }
            HStack {
                Text("Screen Recording access")
                Spacer()
                if model.screenCaptureGranted {
                    Text("Granted").foregroundStyle(ui.dim)
                } else {
                    Button("Open System Settings…") {
                        _ = CGRequestScreenCaptureAccess()
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ui.accent)
                }
            }
        }
    }

    private func textRow(_ label: String, placeholder: String, text: Binding<String>, width: CGFloat) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .frame(width: width)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(ui.line, lineWidth: 1))
        }
    }

    private func statusRow(_ label: String, items: [String], empty: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
            Spacer()
            Text(items.isEmpty ? empty : items.joined(separator: ", "))
                .foregroundStyle(items.isEmpty ? ui.faint : ui.dim)
                .multilineTextAlignment(.trailing)
        }
    }

    /// A port number, kept within 1024...65535; applied with Enter or on leaving the box.
    private func portRow(_ title: String, _ key: WritableKeyPath<KramaConfig, Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            NumberBox(value: Double(model.config[keyPath: key]), range: Double(KramaConfig.oscPorts.lowerBound)...Double(KramaConfig.oscPorts.upperBound), width: 70) {
                model.config[keyPath: key] = Int($0.rounded())
            }
        }
    }
}

/// Global 3D viewport stage settings applied to all `Model3DNode` previews and the dedicated 3D Stage lens.
private struct Stage3DPane: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    private var bgColorBinding: Binding<Color> {
        Binding(
            get: {
                let rgb = KramaCore.RGBColor(hex: model.config.stageBackground) ?? KramaCore.RGBColor(r: 0.07, g: 0.08, b: 0.11)
                return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: rgb.a)
            },
            set: { next in
                guard let ns = NSColor(next).usingColorSpace(.sRGB) else { return }
                let hex = KramaCore.RGBColor(
                    r: Double(ns.redComponent),
                    g: Double(ns.greenComponent),
                    b: Double(ns.blueComponent),
                    a: Double(ns.alphaComponent)
                ).hex
                model.config.stageBackground = hex
            }
        )
    }

    var body: some View {
        SettingsGroup(title: "Satin PBR Engine (4× MSAA · Linear HDR)",
                      note: "Renders 3D Stage & standalone 3D nodes in linear rgba16Float HDR with 4× MSAA, Jimenez physically-based bloom, and ACES / Three.js AgX tone mapping.") {
            ToggleRow("Real-time directional shadows", isOn: model.config.stageSatinShadows) {
                model.config.stageSatinShadows.toggle()
            }
            ToggleRow("Studio HDRI image-based lighting (IBL)", isOn: model.config.stageSatinIBL) {
                model.config.stageSatinIBL.toggle()
            }
            ToggleRow("Matte shadow-catching studio floor", isOn: model.config.stageSatinFloor) {
                model.config.stageSatinFloor.toggle()
            }
            ToggleRow("HDR physically-based bloom (Jimenez)", isOn: model.config.stageBloom) {
                model.config.stageBloom.toggle()
            }
            if model.config.stageBloom {
                SliderRow("Bloom intensity", value: model.config.stageBloomIntensity, range: 0.0...1.5,
                          readout: String(format: "%.2f", model.config.stageBloomIntensity)) {
                    model.config.stageBloomIntensity = ($0 * 20).rounded() / 20
                }
                SliderRow("Bloom threshold", value: model.config.stageBloomThreshold, range: 0.2...3.0,
                          readout: String(format: "%.2f", model.config.stageBloomThreshold)) {
                    model.config.stageBloomThreshold = ($0 * 20).rounded() / 20
                }
            }
            InlineChooser(
                label: "Tone mapping",
                options: [
                    ("ACES", "ACES"),
                    ("AgX", "AgX (Three.js)"),
                    ("None", "None"),
                ],
                selected: model.config.stageTonemapping
            ) {
                model.config.stageTonemapping = $0
            }
            SliderRow("HDR exposure", value: model.config.stageExposure, range: 0.2...3.0,
                      readout: String(format: "%.2f", model.config.stageExposure)) {
                model.config.stageExposure = ($0 * 20).rounded() / 20
            }
            ToggleRow("XeGTAO screen-space ambient occlusion (1× MRT)", isOn: model.config.stageSatinSSAO) {
                model.config.stageSatinSSAO.toggle()
            }
            ToggleRow("Bokeh depth of field (DoF)", isOn: model.config.stageSatinDoF) {
                model.config.stageSatinDoF.toggle()
            }
            ToggleRow("HDRI environment skybox dome", isOn: model.config.stageSatinSkybox) {
                model.config.stageSatinSkybox.toggle()
            }
        }
        SettingsGroup(title: "Shading & Inspection Pass",
                      note: "Applies live to all 3D Model pane previews and the dedicated 3D Stage lens.") {
            InlineChooser(
                label: "Render pass",
                options: [
                    ("lit", "Lit PBR"),
                    ("wireframe", "Wireframe"),
                    ("normals", "Normals"),
                    ("uv", "UV"),
                    ("depth", "Depth"),
                    ("albedo", "Albedo"),
                    ("roughness", "Roughness"),
                    ("metallic", "Metallic"),
                ],
                selected: model.config.stageRenderPass
            ) {
                model.config.stageRenderPass = $0
            }
        }
        SettingsGroup(title: "Viewport Guides & Backdrop", note: "Toggle spatial helpers and viewport clear color.") {
            ToggleRow("Show reference ground grid", isOn: model.config.stageShowGrid) {
                model.config.stageShowGrid.toggle()
            }
            ToggleRow("Show world XYZ origin axes", isOn: model.config.stageShowAxes) {
                model.config.stageShowAxes.toggle()
            }
            HStack {
                Text("Viewport background")
                Spacer()
                Text(model.config.stageBackground)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ui.dim)
                ColorPicker("", selection: bgColorBinding, supportsOpacity: true)
                    .labelsHidden()
                if model.config.stageBackground != "#12151C" {
                    Button("Reset") { model.config.stageBackground = "#12151C" }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(ui.accent)
                }
            }
        }
    }
}

/// Canvas frame rate, shader texture resolution scale and screenshot sizing.
private struct PerformancePane: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    private var fpsKey: String { String(model.config.targetFPS) }
    private var scaleKey: String {
        if abs(model.config.renderScale - 0.5) < 0.01 { return "0.5" }
        if abs(model.config.renderScale - 0.75) < 0.01 { return "0.75" }
        if abs(model.config.renderScale - 1.0) < 0.01 { return "1" }
        return "\(Int((model.config.renderScale * 100).rounded()))%"
    }

    var body: some View {
        SettingsGroup(title: "Rendering", note: "Lower shader resolution scale speeds up heavy multi-pass shaders while keeping terminal text crisp at native Retina resolution.") {
            InlineChooser(label: "Target frame rate",
                          options: KramaConfig.fpsChoices.map { (String($0), "\($0) FPS") },
                          selected: fpsKey) {
                if let fps = Int($0) { model.config.targetFPS = fps }
            }
            InlineChooser(label: "Shader resolution scale",
                          options: [("0.5", "50% (Half)"), ("0.75", "75%"), ("1", "100% (Native)")],
                          selected: scaleKey) {
                if let scale = Double($0) { model.config.renderScale = scale }
            }
            InlineChooser(label: "Shader output size",
                          options: [("match", "Match Pane"), ("1280x720", "720p (1280×720)"), ("1920x1080", "1080p (1920×1080)"),
                                    ("1080x1920", "Vertical (1080×1920)"), ("3840x2160", "4K (3840×2160)")],
                          selected: model.config.shaderResolution) {
                model.config.shaderResolution = $0
            }
            ToggleRow("Pause minimized preview panes", isOn: model.config.pauseMinimizedPreviews) {
                model.config.pauseMinimizedPreviews.toggle()
            }
        }
        SettingsGroup(title: "Screenshots & Capture", note: "Default longest side in pixels when calling `krm screenshot` or agent captures without --max (0 = full canvas resolution).") {
            HStack {
                Text("Default screenshot max side")
                Spacer()
                NumberBox(value: Double(model.config.screenshotMax),
                          range: Double(KramaConfig.screenshotMaxRange.lowerBound)...Double(KramaConfig.screenshotMaxRange.upperBound),
                          width: 68) {
                    model.config.screenshotMax = Int($0.rounded())
                }
                Text("px").foregroundStyle(ui.dim)
            }
        }
    }
}

private struct ToggleRow: View {
    let title: String
    let isOn: Bool
    let toggle: () -> Void
    init(_ title: String, isOn: Bool, toggle: @escaping () -> Void) {
        self.title = title; self.isOn = isOn; self.toggle = toggle
    }
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            CheckBox(isOn: isOn, toggle: toggle)
                .accessibilityLabel(title)
        }
    }
}

private struct SliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let readout: String
    let onChange: (Double) -> Void
    @Environment(\.ui) private var ui

    init(_ title: String, value: Double, range: ClosedRange<Double>, readout: String, onChange: @escaping (Double) -> Void) {
        self.title = title; self.value = value; self.range = range; self.readout = readout; self.onChange = onChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(readout).foregroundStyle(ui.dim).monospacedDigit()
            }
            ThinSlider(value: value, range: range) { v, _ in onChange(v) }
                .accessibilityLabel(title)
        }
    }
}

/// The save status and the buttons that act on the whole config, under every section.
private struct SettingsFooter: View {
    @Bindable var model: SettingsModel
    @Environment(\.ui) private var ui

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(ui.line).frame(height: 1)
            HStack(spacing: 16) {
                Text(model.status.isEmpty ? "Changes apply at once and are saved." : model.status)
                    .font(.system(size: 10)).foregroundStyle(ui.dim)
                Spacer()
                Button("Restore Defaults") { model.config = KramaConfig() }
                Button("Type File Path") { model.onTypePath?() }
                    .help("Types the config file's path at the Krama prompt")
            }
            .font(.system(size: 11))
            .buttonStyle(.plain)
            .foregroundStyle(ui.accent)
        }
    }
}
