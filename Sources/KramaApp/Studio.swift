import AppKit
import KramaCore
import SwiftUI

/// The studio layout (KRAMA_SPEC.md Phase 3b step 3): a toolbar along the top and, on the left,
/// the panes as a list above the file search.

/// What the toolbar and the panes list show, and what their buttons do.
@MainActor @Observable
final class StudioModel {
    struct Pane: Equatable {
        var name: String
        var kind: String
        var selected: Bool
        var minimized: Bool
        var soloed: Bool = false
        var onOutput: Bool = false
        var hasError: Bool = false
        var dirty: Bool = false
        var bypassed: Bool = false
        var frozen: Bool = false
        var pinned: Bool = false
    }
    var panes: [Pane] = [] {
        didSet { if oldValue.count != panes.count { onLayoutChange?() } }
    }
    var panesOpen = true {
        didSet { onLayoutChange?() }
    }
    var bpm = 120.0
    var beatPhase = 0.0
    var transportPlaying = true
    var transportTime = "00:00.0"
    var transportSpeed = 1.0
    var clockSource: ClockSource = .internal
    var clockLocked: Bool = true
    var clockTimecode: String = "00:00:00:00"
    var clockStatus: String = "Internal"
    var clockLockTimeline: Bool = true
    var midiClockOut: Bool = false
    var audioNodeNames: [String] = []
    var ltcNodeName: String? = nil
    var activeLens: KramaLens = .workbench
    var boardFloating = false
    var searchOpen = false
    var inspectorOpen = false
    var deckOpen = false
    var surfaceOpen = false
    var hasOutput = false
    var outputBlackout = false
    var isRecording = false
    var showMode = false
    var canUndo = false
    var canRedo = false
    var ui = UIColors(KramaConfig().terminal)
    @ObservationIgnored var onSelect: ((String) -> Void)?
    @ObservationIgnored var onSendToOutput: ((String) -> Void)?
    @ObservationIgnored var onMinimize: ((String) -> Void)?
    @ObservationIgnored var onSolo: ((String) -> Void)?
    @ObservationIgnored var onClose: ((String) -> Void)?
    @ObservationIgnored var onAction: ((ToolbarAction) -> Void)?
    @ObservationIgnored var onTempo: ((Double) -> Void)?
    @ObservationIgnored var onTap: (() -> Void)?
    @ObservationIgnored var onTransportToggle: (() -> Void)?
    @ObservationIgnored var onTransportReset: (() -> Void)?
    @ObservationIgnored var onSetClockSource: ((ClockSource) -> Void)?
    @ObservationIgnored var onToggleClockLockTimeline: (() -> Void)?
    @ObservationIgnored var onToggleMIDIClockOut: (() -> Void)?
    @ObservationIgnored var onSetLTCNode: ((String?) -> Void)?
    @ObservationIgnored var onLayoutChange: (() -> Void)?

    enum ToolbarAction { case about, lensWorkbench, lensPatchbay, lensBoard, lensStage3D, toggleFloatingBoard, splitRight, splitDown, arrangeBinaryTree, sidebar, inspector, deck, surface, newMix, fullScreen, undo, redo, output, blackout, record, showMode, settings }
}

/// A raised studio toolbar with recessed pill buttons, tempo well + beat pulse, and Settings.
struct StudioToolbar: View {
    @Bindable var model: StudioModel
    private var ui: UIColors { model.ui }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ToolbarDragHandle(ui: ui)
                        ToolbarBrandButton(ui: ui) { model.onAction?(.about) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Full Screen", icon: "arrow.up.left.and.arrow.down.right", help: "Full Screen (⌃⌘F)") { model.onAction?(.fullScreen) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Work", icon: "rectangle.split.2x2", help: "Workbench Lens (⌘1)", on: model.activeLens == .workbench, activeTint: ui.accent) { model.onAction?(.lensWorkbench) }
                        ToolbarButton(title: "Patch", icon: "point.3.connected.trianglepath.dotted", help: "Patchbay Lens (⌘2)", on: model.activeLens == .patchbay, activeTint: ui.secondaryAccent) { model.onAction?(.lensPatchbay) }
                        ToolbarButton(title: "Board", icon: "rectangle.3.group", help: "Moodboard Lens (⌘3)", on: model.activeLens == .board, activeTint: ui.catImage) { model.onAction?(.lensBoard) }
                        ToolbarButton(title: "Float Board", icon: model.boardFloating ? "pip.fill" : "pip", help: "Float Moodboard window over Workbench & Patchbay", on: model.boardFloating, activeTint: ui.catImage, iconOnly: true) { model.onAction?(.toggleFloatingBoard) }
                        ToolbarButton(title: "Stage", icon: "cube.transparent", help: "3D Stage Lens (⌘6)", on: model.activeLens == .stage3d, activeTint: ui.catLiveIO) { model.onAction?(.lensStage3D) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Split Right", icon: "rectangle.split.2x1", help: "Split Right (⌘D)", disabled: model.showMode) { model.onAction?(.splitRight) }
                        ToolbarButton(title: "Split Down", icon: "rectangle.split.1x2", help: "Split Down (⇧⌘D)", disabled: model.showMode) { model.onAction?(.splitDown) }
                        ToolbarButton(title: "Tree", icon: "square.grid.2x2", help: "Organize preview panes into a balanced Binary Tree layout (⌘B)") { model.onAction?(.arrangeBinaryTree) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Sidebar", icon: "sidebar.left", help: "Left Sidebar (⇧⌘F)", on: model.searchOpen) { model.onAction?(.sidebar) }
                        ToolbarButton(title: "Inspector", icon: "sidebar.right", help: "Inspector (⌘I)", on: model.inspectorOpen) { model.onAction?(.inspector) }
                        ToolbarButton(title: "Deck", icon: "square.grid.3x2", help: "Show Deck (⌘4)", on: model.deckOpen, activeTint: ui.catVideo) { model.onAction?(.deck) }
                        ToolbarButton(title: "Surface", icon: "slider.horizontal.3", help: "Control Surface (⌘5)", on: model.surfaceOpen, activeTint: ui.secondaryAccent) { model.onAction?(.surface) }
                        ToolbarButton(title: "Mix", icon: "square.stack.3d.up", help: "Create a Mix node with layer blend modes (⇧⌘M)", disabled: model.showMode) { model.onAction?(.newMix) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Undo", icon: "arrow.uturn.backward", help: "Undo Setting Change (⌘Z)", iconOnly: true, disabled: !model.canUndo) { model.onAction?(.undo) }
                        ToolbarButton(title: "Redo", icon: "arrow.uturn.forward", help: "Redo Setting Change (⇧⌘Z)", iconOnly: true, disabled: !model.canRedo) { model.onAction?(.redo) }
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        ToolbarButton(title: "Output", icon: "display", help: "Send focused preview to external Output window", on: model.hasOutput, activeTint: ui.catLiveIO) { model.onAction?(.output) }
                        if model.hasOutput {
                            ToolbarButton(title: "Blackout", icon: "moon.fill", help: "Cut external Output window to black",
                                          on: model.outputBlackout, activeTint: Color(.sRGB, red: 0.96, green: 0.30, blue: 0.30)) { model.onAction?(.blackout) }
                        }
                        ToolbarButton(title: model.isRecording ? "Stop REC" : "REC", icon: model.isRecording ? "stop.circle.fill" : "record.circle",
                                      help: model.isRecording ? "Stop GPU movie recording" : "Start GPU movie recording (ProRes/MP4)",
                                      on: model.isRecording, activeTint: Color(.sRGB, red: 0.96, green: 0.30, blue: 0.30)) { model.onAction?(.record) }
                        ToolbarButton(title: model.showMode ? "LIVE" : "Show",
                                      icon: model.showMode ? "lock.fill" : "lock.open",
                                      help: model.showMode ? "Show Mode active (requires confirmation to unlock, ⇧⌘↩)" : "Enter Show Mode: lock destructive edits, hide editors & prevent sleep (⇧⌘↩)",
                                      on: model.showMode, activeTint: Color(.sRGB, red: 0.96, green: 0.48, blue: 0.18)) { model.onAction?(.showMode) }
                    }
                    .frame(maxHeight: .infinity)
                }
                HStack(spacing: 5) {
                    Button { model.onTransportToggle?() } label: {
                        Image(systemName: model.transportPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(model.transportPlaying ? ui.accent : ui.secondaryAccent)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(model.transportPlaying ? "Pause Master Clock" : "Play Master Clock")
                    Button { model.onTransportReset?() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(ui.dim)
                            .frame(width: 13, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset Master Clock to 00:00.0")
                    Text(model.transportTime)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(model.transportPlaying ? ui.text : ui.dim)
                        .lineLimit(1)
                        .frame(minWidth: 46, alignment: .trailing)
                        .help("Master Clock elapsed time")
                }
                .fixedSize()
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.transportPlaying ? ui.line : ui.secondaryAccent.opacity(0.6), lineWidth: 1))
                HStack(spacing: 6) {
                    Circle()
                        .fill(ui.catAudio.opacity(max(0.28, 1.0 - model.beatPhase)))
                        .frame(width: 6, height: 6)
                        .help("Beat clock pulse")
                    Text("TEMPO")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(ui.faint)
                        .lineLimit(1)
                    NumberBox(value: model.bpm, range: 20...300, width: 38, step: 1) { model.onTempo?($0) }
                    Text("BPM")
                        .font(.system(size: 9))
                        .foregroundStyle(ui.dim)
                        .lineLimit(1)
                    Button { model.onTap?() } label: {
                        Text("TAP")
                            .font(.system(size: 8.5, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(ui.accent)
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(ui.accent.opacity(0.20), in: RoundedRectangle(cornerRadius: 3))
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.accent.opacity(0.85), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Tap in time with the music to set the tempo")
                }
                .fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                Menu {
                    Section("Clock Sync Source") {
                        ForEach(ClockSource.allCases, id: \.self) { src in
                            Button {
                                model.onSetClockSource?(src)
                            } label: {
                                if model.clockSource == src {
                                    Label(src.label, systemImage: "checkmark")
                                } else {
                                    Text(src.label)
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        model.onToggleClockLockTimeline?()
                    } label: {
                        Label("Lock Timeline to External Clock", systemImage: model.clockLockTimeline ? "checkmark" : "circle")
                    }
                    Button {
                        model.onToggleMIDIClockOut?()
                    } label: {
                        Label("Send MIDI Clock Out (24 PPQN)", systemImage: model.midiClockOut ? "checkmark" : "circle")
                    }
                    if model.clockSource == .ltc || !model.audioNodeNames.isEmpty {
                        Divider()
                        Menu("LTC Audio Input") {
                            Button {
                                model.onSetLTCNode?(nil)
                            } label: {
                                if model.ltcNodeName == nil { Label("Auto (First Audio Node)", systemImage: "checkmark") }
                                else { Text("Auto (First Audio Node)") }
                            }
                            ForEach(model.audioNodeNames, id: \.self) { name in
                                Button {
                                    model.onSetLTCNode?(name)
                                } label: {
                                    if model.ltcNodeName == name { Label(name, systemImage: "checkmark") }
                                    else { Text(name) }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.clockSource == .internal ? ui.dim : (model.clockLocked ? ui.statusSuccess : ui.statusWarning))
                            .frame(width: 6, height: 6)
                        Text(model.clockSource.shortLabel)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(model.clockSource == .internal ? ui.dim : ui.text)
                        if model.clockSource.isTimecode {
                            Text(model.clockTimecode)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced).monospacedDigit())
                                .foregroundStyle(model.clockLocked ? ui.statusSuccess : ui.statusWarning)
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(
                        model.clockSource == .internal ? ui.line : (model.clockLocked ? ui.statusSuccess.opacity(0.65) : ui.statusWarning.opacity(0.65)),
                        lineWidth: 1
                    ))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(model.clockStatus)
                Rectangle().fill(ui.line).frame(width: 1, height: 14)
                ToolbarButton(title: "Settings", icon: "gearshape", help: "Settings (⌘,)", iconOnly: true) { model.onAction?(.settings) }
            }
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            Rectangle().fill(ui.line).frame(height: 1)
        }
        .font(.system(size: 11))
        .background(ui.raised)
        .tint(ui.accent)
        .environment(\.ui, ui)
    }

    static let height: CGFloat = 34
}

private struct ToolbarBrandButton: View {
    let ui: UIColors
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let mark = KramaBrandAssets.logoMark {
                    Image(nsImage: mark)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 18, height: 18)
                }
                Text("KRAMA")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .tracking(1.1)
                    .foregroundStyle(hovered ? ui.text : ui.text.opacity(0.88))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(hovered ? ui.control : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("About Krama")
    }
}

private struct ToolbarDragHandle: View {
    let ui: UIColors
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 3) {
                    Circle().fill(ui.dim.opacity(0.65)).frame(width: 2.2, height: 2.2)
                    Circle().fill(ui.dim.opacity(0.65)).frame(width: 2.2, height: 2.2)
                }
            }
        }
        .frame(width: 14, height: 22)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { _ in
                    guard let event = NSApp.currentEvent,
                          event.type == .leftMouseDragged || event.type == .leftMouseDown else { return }
                    (NSApp.keyWindow ?? NSApp.mainWindow)?.performDrag(with: event)
                }
        )
        .help("Drag to move window")
    }
}

private struct ToolbarButton: View {
    let title: String
    let icon: String
    let help: String
    var on = false
    var activeTint: Color? = nil
    var iconOnly = false
    var disabled = false
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.ui) private var ui

    var body: some View {
        let onColor = activeTint ?? ui.accent
        let compact = iconOnly || ui.compactMode
        Button(action: action) {
            Group {
                if compact {
                    Image(systemName: icon)
                } else {
                    Label(title, systemImage: icon)
                        .lineLimit(1)
                }
            }
            .fixedSize()
            .font(.system(size: 10.5, weight: on ? .semibold : .medium))
            .foregroundStyle(disabled ? ui.faint : (on ? ui.text : (hovered ? ui.text : ui.dim)))
            .padding(.horizontal, compact ? 6 : 8)
            .padding(.vertical, 4)
            .background(
                (on ? onColor.opacity(0.20) : (hovered ? ui.panel : ui.panel.opacity(0.65))),
                in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(on ? onColor.opacity(0.80) : ui.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(title)
    }
}

/// Every pane as a row: its icon, name, status and quick actions; the selected one in the
/// accent colour. Clicking a row selects that pane, and brings a minimized one back.
struct PanesList: View {
    @Bindable var model: StudioModel
    private var ui: UIColors { model.ui }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Panes", open: $model.panesOpen) {}
            if model.panesOpen {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.panes, id: \.name) { pane in
                            PaneRow(pane: pane, model: model)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .background(ui.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(ui.line).frame(width: 1) }  // the panel's edge, as under it
        .tint(ui.accent)
        .environment(\.ui, ui)
    }
}

private struct PaneRow: View {
    let pane: StudioModel.Pane
    @Bindable var model: StudioModel
    @State private var hovered = false
    @Environment(\.ui) private var ui

    var body: some View {
        let catColor = ui.patchbayCategoryColor(forKind: pane.kind)
        let rowAccent = catColor
        HStack(spacing: 6) {
            Button { model.onSelect?(pane.name) } label: {
                HStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(catColor.opacity(pane.selected ? 0.28 : 0.18))
                            .frame(width: 18, height: 18)
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(catColor.opacity(pane.selected ? 0.65 : 0.35), lineWidth: 1)
                            .frame(width: 18, height: 18)
                        Image(systemName: icon(for: pane.kind))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(catColor)
                    }
                    .help("\(pane.kind.capitalized) pane: \(pane.name)")
                    Text(pane.name)
                        .fontWeight(pane.selected ? .semibold : .medium)
                        .foregroundStyle(pane.minimized ? ui.faint : ui.text)
                        .lineLimit(1)
                    if pane.hasError {
                        Text("⚠︎")
                            .font(.system(size: 10))
                            .foregroundStyle(Color(.sRGB, red: 1, green: 0.42, blue: 0.42))
                            .help("Shader compile error")
                    }
                    if pane.dirty {
                        Text("●")
                            .font(.system(size: 8))
                            .foregroundStyle(rowAccent)
                            .help("Unsaved changes")
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(pane.selected ? .isSelected : [])

            if hovered {
                HStack(spacing: 4) {
                    if pane.kind != "output" && pane.kind != "code" && pane.kind != "terminal" {
                        Button { model.onSendToOutput?(pane.name) } label: {
                            Image(systemName: "display")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(pane.onOutput ? ui.catLiveIO : ui.dim)
                                .frame(width: 14)
                        }
                        .help(pane.onOutput ? "Currently live on Output" : "Send to external Output window")
                    }
                    Button { model.onMinimize?(pane.name) } label: {
                        Text(pane.minimized ? "+" : "–").frame(width: 16, height: 18).contentShape(Rectangle())
                    }
                    .help(pane.minimized ? "Restore pane" : "Minimize pane")
                    Button { model.onSolo?(pane.name) } label: {
                        Text("□").frame(width: 16, height: 18).contentShape(Rectangle()).foregroundStyle(pane.soloed ? rowAccent : ui.dim)
                    }
                    .help(pane.soloed ? "Restore soloed panes" : "Solo pane")
                    if !model.showMode {
                        Button { model.onClose?(pane.name) } label: {
                            Text("✕").frame(width: 16, height: 18).contentShape(Rectangle())
                        }
                        .help("Close pane")
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(ui.dim)
            } else {
                HStack(spacing: 4) {
                    if pane.onOutput {
                        Text("AIR")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(ui.catLiveIO)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(ui.catLiveIO.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.catLiveIO.opacity(0.55), lineWidth: 1))
                    }
                    if pane.soloed {
                        Text("□").font(.system(size: 9)).foregroundStyle(rowAccent)
                    }
                    Text(pane.minimized ? "min" : shortKind(pane.kind))
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(catColor.opacity(pane.minimized ? 0.55 : 1.0))
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(catColor.opacity(pane.minimized ? 0.20 : 0.40), lineWidth: 1))
                }
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(
            pane.selected ? catColor.opacity(0.18) : (hovered ? catColor.opacity(0.11) : catColor.opacity(0.05)),
            in: RoundedRectangle(cornerRadius: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(pane.selected ? catColor.opacity(0.65) : catColor.opacity(0.22), lineWidth: 1)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(catColor.opacity(pane.selected ? 1.0 : 0.72))
                .frame(width: 3)
                .padding(.vertical, 2)
        }
        .padding(.horizontal, 4).padding(.vertical, 1.5)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private func shortKind(_ kind: String) -> String {
        switch kind {
        case "terminal": return "term"
        case "markdown": return "md"
        case "syphon-in": return "syph-in"
        case "camera-in": return "cam"
        case "monitor": return "mon"
        case "mlx": return "mlx"
        case "vision-pose": return "pose"
        case "agent": return "ai"
        case "syphon-out": return "syph-out"
        case "output": return "out"
        default: return kind
        }
    }

    private func icon(for kind: String) -> String {
        switch kind {
        case "terminal": return "terminal"
        case "shader": return "circle.hexagongrid"
        case "video": return "film"
        case "audio": return "waveform"
        case "image": return "photo"
        case "code": return "chevron.left.forwardslash.chevron.right"
        case "app": return "macwindow"
        case "web": return "globe"
        case "output": return "display"
        case "camera-in": return "web.camera"
        case "monitor": return "waveform.path.ecg"
        case "mlx": return "sparkles"
        case "vision-pose": return "figure.arms.open"
        case "agent": return "brain.head.profile"
        case "syphon-in": return "arrow.down.left.video"
        case "syphon-out": return "arrow.up.right.video"
        case "ndi-in": return "dot.radiowaves.left.and.right"
        case "ndi-out": return "antenna.radiowaves.left.and.right"
        case "surface": return "viewfinder"
        case "mix": return "square.stack.3d.up"
        case "cue": return "list.bullet.rectangle"
        default: return "doc.text"
        }
    }
}

/// The left side panel: the panes list on top, draggable divider, and the Spotlight/Vault browser under it.
@MainActor
final class LeftPanel: NSView {
    enum BrowserTab: Int { case spotlight = 0, vault = 1 }

    let panes: NSView
    let search: SearchPanel
    let vault: NSView
    var desiredPanesHeight: (() -> CGFloat)?
    var isPanesOpen: (() -> Bool)?
    var onSelectTab: ((BrowserTab) -> Void)?
    private(set) var activeTab: BrowserTab = .spotlight

    private let splitter = NSView()
    private let splitterLine = NSView()
    private let splitterGrip = NSView()
    private let tabBar = NSView()
    private let tabDivider = NSView()
    private let spotlightButton = NSButton(title: "Spotlight", target: nil, action: nil)
    private let vaultButton = NSButton(title: "Vault", target: nil, action: nil)
    private var customPanesHeight: CGFloat? = nil
    private var draggingSplitter = false
    private var dragStartY: CGFloat = 0
    private var dragStartHeight: CGFloat = 0
    private var lineColor = NSColor.separatorColor
    private var accentColor = NSColor.controlAccentColor
    private var dimColor = NSColor.secondaryLabelColor
    private var textColor = NSColor.labelColor
    private var panelColor = NSColor.windowBackgroundColor

    static let splitterHeight: CGFloat = 6
    static let tabBarHeight: CGFloat = 26

    init(panes: NSView, search: SearchPanel, vault: NSView) {
        self.panes = panes; self.search = search; self.vault = vault
        super.init(frame: .zero)
        wantsLayer = true
        panes.wantsLayer = true
        panes.layer?.masksToBounds = true
        search.wantsLayer = true
        search.layer?.masksToBounds = true
        vault.wantsLayer = true
        vault.layer?.masksToBounds = true
        vault.isHidden = true

        splitter.wantsLayer = true
        splitterLine.wantsLayer = true
        splitterGrip.wantsLayer = true
        splitterGrip.layer?.cornerRadius = 1
        splitter.addSubview(splitterLine)
        splitter.addSubview(splitterGrip)

        tabBar.wantsLayer = true
        tabDivider.wantsLayer = true
        for (idx, btn) in [spotlightButton, vaultButton].enumerated() {
            btn.tag = idx
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 4
            btn.target = self
            btn.action = #selector(tabClicked(_:))
            tabBar.addSubview(btn)
        }
        tabBar.addSubview(tabDivider)

        addSubview(panes)
        addSubview(tabBar)
        addSubview(search)
        addSubview(vault)
        addSubview(splitter)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func setBrowserTab(_ tab: BrowserTab) {
        activeTab = tab
        search.isHidden = (tab != .spotlight)
        vault.isHidden = (tab != .vault)
        styleTabBar()
        onSelectTab?(tab)
    }

    @objc private func tabClicked(_ sender: NSButton) {
        setBrowserTab(BrowserTab(rawValue: sender.tag) ?? .spotlight)
    }

    func applyTheme(_ config: KramaConfig, darkMode: Bool) {
        let pal = config.theme.palette(terminal: config.terminal, darkMode: config.theme == .system ? darkMode : config.terminal.background.isDark)
        lineColor = NSColor(srgbRed: pal.line.r, green: pal.line.g, blue: pal.line.b, alpha: 1)
        accentColor = NSColor(srgbRed: pal.accent.r, green: pal.accent.g, blue: pal.accent.b, alpha: 1)
        dimColor = NSColor(srgbRed: pal.dim.r, green: pal.dim.g, blue: pal.dim.b, alpha: 1)
        textColor = NSColor(srgbRed: pal.text.r, green: pal.text.g, blue: pal.text.b, alpha: 1)
        panelColor = NSColor(srgbRed: pal.panel.r, green: pal.panel.g, blue: pal.panel.b, alpha: 1)
        layer?.backgroundColor = panelColor.cgColor
        updateSplitterStyle()
        styleTabBar()
    }

    private func styleTabBar() {
        tabDivider.layer?.backgroundColor = lineColor.cgColor
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        for (idx, btn) in [spotlightButton, vaultButton].enumerated() {
            let active = (activeTab.rawValue == idx)
            let title = idx == 0 ? "Spotlight" : "Vault"
            btn.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: font,
                .foregroundColor: active ? accentColor : dimColor,
            ])
            btn.layer?.backgroundColor = active ? accentColor.withAlphaComponent(0.14).cgColor : NSColor.clear.cgColor
        }
    }

    private func updateSplitterStyle() {
        splitterLine.layer?.backgroundColor = (draggingSplitter ? accentColor : lineColor).cgColor
        splitterGrip.layer?.backgroundColor = (draggingSplitter ? accentColor : lineColor).cgColor
    }

    private func currentListHeight() -> CGFloat {
        let collapsed: CGFloat = 29
        if isPanesOpen?() == false { return collapsed }
        let minOpen: CGFloat = 72
        let maxOpen = max(minOpen, bounds.height - Self.splitterHeight - 140)
        if let custom = customPanesHeight {
            return min(max(custom, minOpen), maxOpen)
        }
        let desired = desiredPanesHeight?() ?? min(bounds.height * 0.40, 260)
        return min(max(desired, collapsed), min(maxOpen, max(240, bounds.height * 0.50)))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let superview {
            let local = convert(point, from: superview)
            if splitter.frame.insetBy(dx: 0, dy: -2).contains(local) { return self }
        }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        if isPanesOpen?() != false {
            addCursorRect(splitter.frame.insetBy(dx: 0, dy: -2), cursor: .resizeUpDown)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard isPanesOpen?() != false, splitter.frame.insetBy(dx: 0, dy: -2).contains(pt) else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            customPanesHeight = nil
            draggingSplitter = false
            updateSplitterStyle()
            needsLayout = true
            layoutSubtreeIfNeeded()
            return
        }
        draggingSplitter = true
        dragStartY = pt.y
        dragStartHeight = currentListHeight()
        updateSplitterStyle()
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggingSplitter else { super.mouseDragged(with: event); return }
        let pt = convert(event.locationInWindow, from: nil)
        let deltaY = dragStartY - pt.y  // dragging down shrinks search / grows panes
        let minOpen: CGFloat = 72
        let maxOpen = max(minOpen, bounds.height - Self.splitterHeight - 140)
        customPanesHeight = min(max(dragStartHeight + deltaY, minOpen), maxOpen)
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.invalidateCursorRects(for: self)
    }

    override func mouseUp(with event: NSEvent) {
        if draggingSplitter {
            draggingSplitter = false
            updateSplitterStyle()
            window?.invalidateCursorRects(for: self)
        } else {
            super.mouseUp(with: event)
        }
    }

    override func layout() {
        super.layout()
        let listHeight = currentListHeight()
        let divH = Self.splitterHeight
        let tabH = Self.tabBarHeight
        panes.frame = NSRect(x: 0, y: bounds.height - listHeight, width: bounds.width, height: listHeight)
        let divY = bounds.height - listHeight - divH
        splitter.frame = NSRect(x: 0, y: max(0, divY), width: bounds.width, height: divH)
        splitterLine.frame = NSRect(x: 0, y: (divH - 1) / 2, width: max(0, bounds.width - 1), height: 1)
        let gripW: CGFloat = 26
        splitterGrip.frame = NSRect(x: (bounds.width - gripW) / 2, y: (divH - 2) / 2, width: gripW, height: 2)
        let contentTop = max(0, divY)
        let tabY = max(0, contentTop - tabH)
        tabBar.frame = NSRect(x: 0, y: tabY, width: bounds.width, height: min(tabH, contentTop))
        let halfW = max(0, (bounds.width - 20) / 2)
        spotlightButton.frame = NSRect(x: 8, y: 3, width: halfW, height: max(0, tabBar.bounds.height - 6))
        vaultButton.frame = NSRect(x: 12 + halfW, y: 3, width: halfW, height: max(0, tabBar.bounds.height - 6))
        tabDivider.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - 1), height: 1)
        let bodyRect = NSRect(x: 0, y: 0, width: bounds.width, height: tabY)
        search.frame = bodyRect
        vault.frame = bodyRect
        window?.invalidateCursorRects(for: self)
    }
}
