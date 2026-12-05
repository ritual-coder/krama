import AppKit
import KramaCore
import SwiftUI

/// Hosting view for Show Deck so `Space` advances to the next cue only while the Show Deck has focus (`KRAMA_SPEC.md` §12.3).
@MainActor
final class DeckHostingView: NSHostingView<ShowDeckView> {
    private let deckModel: ShowDeckModel

    init(model: ShowDeckModel) {
        self.deckModel = model
        super.init(rootView: ShowDeckView(model: model))
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    @available(*, unavailable) required init(rootView: ShowDeckView) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { !isHidden && bounds.width > 0 && bounds.height > 0 }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if !(window?.firstResponder is NSTextView) {
            window?.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, !(window?.firstResponder is NSTextView) {
            deckModel.onNextCue?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Observable state and callbacks for the Show Deck dock (`KRAMA_SPEC.md` Phase 6.2 & 6.3).
@MainActor @Observable
final class ShowDeckModel {
    var state = ShowDeckState()
    var cueStack = CueStackState()
    var busSources: [InspectorModel.Source] = []
    var bpm: Double = 120.0
    var beatPosition: Double = 0.0
    var ui = UIColors(KramaConfig())
    var availablePanes: [String] = []
    var programPreview: NSImage? = nil
    var previewMonitor: NSImage? = nil
    var programOnOutput = false
    var status = ""

    enum DockTab: String, CaseIterable {
        case deck, split, surface, timeline

        var label: String {
            switch self {
            case .deck: "Deck"
            case .split: "Split"
            case .surface: "Surface"
            case .timeline: "Timeline"
            }
        }
    }

    var dockTab: DockTab = .deck
    var showMonitors: Bool = true
    var controlSurface = ControlSurfaceState()
    var timeline = TimelineState()
    var timelineCurrentValues: [String: Double] = [:]
    var clockSource: ClockSource = .internal
    var clockLocked: Bool = true
    var clockStatus: String = "Internal"
    var clockTimecode: String = "00:00:00:00"
    var clockLockTimeline: Bool = true
    var nodeSnapshots: [ControlSurfaceState.NodeSnapshot] = []
    var macros: [String: Double] = [:]
    var controlDrives: [String: String] = [:]

    @ObservationIgnored var onCaptureCue: ((String?, Double) -> Void)?
    @ObservationIgnored var onGoCue: ((Int) -> Void)?
    @ObservationIgnored var onNextCue: (() -> Void)?
    @ObservationIgnored var onPrevCue: (() -> Void)?
    @ObservationIgnored var onUpdateCue: ((Int, CueItem?) -> Void)?

    @ObservationIgnored var onLaunchClip: ((Int, Int) -> Void)?
    @ObservationIgnored var onLaunchColumn: ((Int) -> Void)?
    @ObservationIgnored var onClearLayer: ((Int) -> Void)?
    @ObservationIgnored var onAddLayer: (() -> Void)?
    @ObservationIgnored var onAddColumn: (() -> Void)?
    @ObservationIgnored var onSetLayerBlend: ((Int, KramaCore.BlendMode) -> Void)?
    @ObservationIgnored var onSetLayerOpacity: ((Int, Double) -> Void)?
    @ObservationIgnored var onToggleLayerBypass: ((Int) -> Void)?
    @ObservationIgnored var onToggleLayerSolo: ((Int) -> Void)?
    @ObservationIgnored var onAssignFile: ((Int, Int) -> Void)?
    @ObservationIgnored var onAssignPane: ((Int, Int, String) -> Void)?
    @ObservationIgnored var onUpdateClip: ((Int, Int, ShowDeckState.Clip?) -> Void)?
    @ObservationIgnored var onToggleBlindPreview: ((Bool) -> Void)?
    @ObservationIgnored var onTakePreview: (() -> Void)?
    @ObservationIgnored var onSetCrossfader: ((Double) -> Void)?
    @ObservationIgnored var onSendProgramToOutput: (() -> Void)?
    @ObservationIgnored var onClose: (() -> Void)?

    @ObservationIgnored var onSetControlParam: ((String, String, ParamValue) -> Void)?
    @ObservationIgnored var onResetControlParam: ((String, String) -> Void)?
    @ObservationIgnored var onSetControlMacro: ((String, Double) -> Void)?
    @ObservationIgnored var onToggleControlPin: ((String, String) -> Void)?
    @ObservationIgnored var onTogglePresentationPane: ((String) -> Void)?
    @ObservationIgnored var onSetSurfaceScope: ((ControlSurfaceState.Scope) -> Void)?
    @ObservationIgnored var onSelectNode: ((String) -> Void)?
    @ObservationIgnored var onChangeTab: ((DockTab) -> Void)?

    // Timeline callbacks (Phase 11.1)
    @ObservationIgnored var onTimelineUpdate: ((TimelineState) -> Void)?
    @ObservationIgnored var onTimelinePlayPause: ((Bool) -> Void)?
    @ObservationIgnored var onTimelineStop: (() -> Void)?
    @ObservationIgnored var onTimelineSeek: ((Double) -> Void)?
    @ObservationIgnored var onTimelineReleaseWait: (() -> Void)?
    @ObservationIgnored var onTimelineAddTrack: ((String, String?, Double, Double) -> Void)?
    @ObservationIgnored var onTimelineOpenNode: (() -> Void)?
    @ObservationIgnored var onTimelineReadCurrentValue: ((String) -> Double?)?
    @ObservationIgnored var onTimelineToggleRecord: ((Bool) -> Void)?
    @ObservationIgnored var onTimelineUndoTake: (() -> Void)?
    @ObservationIgnored var onTimelineSimplifyTrack: ((UUID?) -> Void)?
    @ObservationIgnored var onClockSourceChange: ((ClockSource) -> Void)?
    @ObservationIgnored var onClockToggleLock: (() -> Void)?
}

/// Resolume + Isadora inspired Show Deck: Layers × Columns clip grid, quantized launching,
/// clip autopilot, beat-matched video scaling, and Preview/Program blind-edit staging.
struct ShowDeckView: View {
    @Bindable var model: ShowDeckModel
    @State private var selection: DeckSelection? = nil
    @State private var surfaceWidth: CGFloat = 340
    @State private var cueWidth: CGFloat = 220
    @State private var detailWidth: CGFloat = 248
    @State private var monitorWidth: CGFloat = 204
    private var ui: UIColors { model.ui }

    enum DeckSelection: Equatable {
        case clip(layer: Int, column: Int)
        case cue(UUID)
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(ui.line).frame(height: 1)
            headerBar
            Rectangle().fill(ui.line).frame(height: 1)
            GeometryReader { geo in
                let totalW = geo.size.width
                let maxMonitor = max(156, min(360, totalW * 0.30))
                let effMonitor: CGFloat = model.showMonitors ? min(max(monitorWidth, 156), maxMonitor) : 0
                let remAfterMon = max(180, totalW - (model.showMonitors ? effMonitor + 1 : 0))
                let maxDetail = max(180, min(420, remAfterMon * 0.36))
                let effDetail = selection == nil ? 0 : min(max(detailWidth, 180), maxDetail)
                let remAfterDetail = max(180, remAfterMon - (selection == nil ? 0 : effDetail + 1))
                let maxCue = max(176, min(420, remAfterDetail * 0.38))
                let effCue = min(max(cueWidth, 176), maxCue)
                let remAfterCue = max(180, remAfterDetail - effCue - 1)
                let maxSurface = max(220, min(640, remAfterCue - 180))
                let effSurface = min(max(surfaceWidth, 220), maxSurface)

                HStack(spacing: 0) {
                    if model.dockTab == .timeline {
                        TimelineView(model: model)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if model.dockTab == .surface {
                        ControlSurfaceView(model: model)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        if model.dockTab == .split {
                            ControlSurfaceView(model: model)
                                .frame(width: effSurface)
                            DeckResizeDivider(
                                width: $surfaceWidth,
                                minWidth: 220,
                                maxWidth: maxSurface,
                                defaultWidth: 340,
                                direction: 1
                            )
                        }
                        gridArea
                            .frame(minWidth: 160, maxWidth: .infinity)
                        DeckResizeDivider(
                            width: $cueWidth,
                            minWidth: 176,
                            maxWidth: maxCue,
                            defaultWidth: 220,
                            direction: -1
                        )
                        cueStackStrip
                            .frame(width: effCue)
                        if let selection {
                            DeckResizeDivider(
                                width: $detailWidth,
                                minWidth: 180,
                                maxWidth: maxDetail,
                                defaultWidth: 248,
                                direction: -1
                            )
                            detailPane(for: selection)
                                .frame(width: effDetail)
                        }
                    }
                    if model.showMonitors {
                        DeckResizeDivider(
                            width: $monitorWidth,
                            minWidth: 156,
                            maxWidth: maxMonitor,
                            defaultWidth: 204,
                            direction: -1
                        )
                        monitorStrip
                            .frame(width: effMonitor)
                    }
                }
                .frame(width: totalW, height: geo.size.height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ui.panel)
        .foregroundStyle(ui.text)
        .tint(ui.accent)
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }

    private var headerBar: some View {
        let barNum = Int(floor(model.beatPosition / 4.0)) + 1
        let beatNum = (Int(floor(model.beatPosition)) % 4) + 1
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Rectangle().fill(ui.catVideo).frame(width: 3, height: 13)
                Text("SHOW DECK")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(ui.text)
                    .lineLimit(1)
                Text("\(barNum).\(beatNum)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ui.accent)
                    .lineLimit(1)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
            }
            .fixedSize(horizontal: true, vertical: false)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Segments(
                        options: ShowDeckModel.DockTab.allCases.map(\.label),
                        selected: model.dockTab.label,
                        tint: ui.catVideo
                    ) { chosen in
                        if let tab = ShowDeckModel.DockTab.allCases.first(where: { $0.label == chosen }) {
                            model.dockTab = tab
                            model.onChangeTab?(tab)
                        }
                    }
                    .frame(width: 244)

                    if model.dockTab != .surface && model.dockTab != .timeline {
                        DeckPillButton(title: "+ Layer", help: "Add a composite layer") { model.onAddLayer?() }
                        DeckPillButton(title: "+ Col", help: "Add a clip column") { model.onAddColumn?() }
                    }

                    if !model.status.isEmpty {
                        Text(model.status)
                            .font(.system(size: 10))
                            .foregroundStyle(ui.dim)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                DeckPillButton(
                    title: model.state.blindPreview ? "Blind Preview: ON" : "Live Program",
                    icon: model.state.blindPreview ? "eye.fill" : "play.fill",
                    active: model.state.blindPreview,
                    activeTint: ui.catLiveIO,
                    help: "When ON, launches & edits go only to Preview without changing live Program"
                ) {
                    model.onToggleBlindPreview?(!model.state.blindPreview)
                }

                HStack(spacing: 5) {
                    Text("PGM").font(.system(size: 8.5, weight: .bold)).foregroundStyle(ui.dim)
                    ThinSlider(
                        value: model.state.crossfader,
                        range: 0...1,
                        tint: ui.catLiveIO,
                        onReset: { model.onSetCrossfader?(0) }
                    ) { v, _ in
                        model.onSetCrossfader?(v)
                    }
                    .frame(width: 78)
                    Text("PRV").font(.system(size: 8.5, weight: .bold)).foregroundStyle(ui.catLiveIO)
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                .fixedSize(horizontal: true, vertical: false)

                DeckPillButton(
                    title: "Take",
                    icon: "arrow.right.to.line",
                    active: hasPendingPreview,
                    activeTint: ui.accent,
                    help: "Cut / commit Preview bus onto live Program"
                ) {
                    model.onTakePreview?()
                }

                Button {
                    model.showMonitors.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(model.showMonitors ? ui.accent : ui.dim)
                        .frame(width: 22, height: 20)
                        .background(model.showMonitors ? ui.accent.opacity(0.14) : ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.showMonitors ? ui.accent.opacity(0.55) : ui.line, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.showMonitors ? "Hide Program & Preview monitors" : "Show Program & Preview monitors")

                Button { model.onClose?() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(ui.dim)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Hide Show Deck (⌘4)")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ui.raised)
    }

    private var hasPendingPreview: Bool {
        model.state.layers.contains { $0.previewColumn != nil } || model.state.crossfader > 0.01
    }

    private var gridArea: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 4) {
                // Column launch bar
                HStack(spacing: 6) {
                    Text("LAYERS")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(ui.faint)
                        .frame(width: 176, alignment: .leading)
                    ForEach(0..<model.state.columns, id: \.self) { col in
                        Button {
                            model.onLaunchColumn?(col)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "play.fill").font(.system(size: 8))
                                Text("Col \(col + 1)")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(ui.text)
                            .frame(width: 132, height: 22)
                            .background(ui.raised, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Trigger column \(col + 1) across all layers")
                    }
                }

                // Layer rows
                ForEach(Array(model.state.layers.enumerated()), id: \.offset) { layerIdx, layer in
                    HStack(spacing: 6) {
                        layerControlStrip(layerIdx: layerIdx, layer: layer)
                            .frame(width: 176)
                        ForEach(0..<model.state.columns, id: \.self) { colIdx in
                            clipCell(layerIdx: layerIdx, colIdx: colIdx, layer: layer)
                                .frame(width: 132, height: 56)
                        }
                    }
                }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func layerControlStrip(layerIdx: Int, layer: ShowDeckState.Layer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(layer.name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(layer.bypass ? ui.faint : ui.text)
                    .lineLimit(1)
                Spacer()
                Button { model.onToggleLayerBypass?(layerIdx) } label: {
                    Text("M")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(layer.bypass ? Color(.sRGB, red: 0.96, green: 0.35, blue: 0.35) : ui.dim)
                        .frame(width: 16, height: 15)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Mute / bypass layer")

                Button { model.onToggleLayerSolo?(layerIdx) } label: {
                    Text("S")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(layer.solo ? ui.accent : ui.dim)
                        .frame(width: 16, height: 15)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(layer.solo ? ui.accent : ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Solo layer")

                Button { model.onClearLayer?(layerIdx) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(ui.dim)
                        .frame(width: 16, height: 15)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Clear active clip on this layer")
            }

            HStack(spacing: 6) {
                Button {
                    let all = KramaCore.BlendMode.allCases
                    let idx = all.firstIndex(of: layer.blendMode) ?? 0
                    model.onSetLayerBlend?(layerIdx, all[(idx + 1) % all.count])
                } label: {
                    Text(layer.blendMode.label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Click to cycle layer blend mode")

                ThinSlider(
                    value: layer.opacity,
                    range: 0...1,
                    tint: ui.accent,
                    onReset: { model.onSetLayerOpacity?(layerIdx, 1.0) }
                ) { v, _ in
                    model.onSetLayerOpacity?(layerIdx, v)
                }
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 6)
        .background(ui.raised, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
    }

    @ViewBuilder
    private func clipCell(layerIdx: Int, colIdx: Int, layer: ShowDeckState.Layer) -> some View {
        let target = DeckSelection.clip(layer: layerIdx, column: colIdx)
        let isEditing = selection == target
        let clip = model.state.clip(layer: layerIdx, column: colIdx)
        let isActive = layer.activeColumn == colIdx
        let isPreview = layer.previewColumn == colIdx
        let isQueued = layer.queued?.column == colIdx

        if let clip {
            let tint = ui.patchbayCategoryColor(forKind: clip.kind)
            let borderColor: Color = isEditing ? tint : (isActive ? ui.accent : (isQueued ? tint : (isPreview ? ui.catLiveIO : ui.line)))
            ZStack(alignment: .topTrailing) {
                Button {
                    model.onLaunchClip?(layerIdx, colIdx)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle().fill(tint).frame(width: 6, height: 6)
                            Text(clip.title)
                                .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                                .foregroundStyle(ui.text)
                                .lineLimit(1)
                            Spacer(minLength: 14)
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            Text(clip.quantize.label)
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(isQueued ? ui.accent : ui.dim)
                            if clip.beatSync {
                                Text("SYNC \(Int(clampingRounded: clip.targetBeats, to: 1...9999))b")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(ui.catAudio)
                            }
                            if clip.autopilot != .off {
                                Text("→\(clip.autopilot.label)")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(ui.secondaryAccent)
                            }
                            Spacer()
                            if isPreview {
                                Text("PRV").font(.system(size: 8, weight: .bold)).foregroundStyle(ui.catLiveIO)
                            } else if isQueued {
                                Text("Q").font(.system(size: 8, weight: .bold)).foregroundStyle(ui.accent)
                            }
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(
                        isActive ? ui.accent.opacity(0.16) : (isPreview ? ui.catLiveIO.opacity(0.12) : ui.chassis),
                        in: RoundedRectangle(cornerRadius: 4)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(borderColor, lineWidth: (isActive || isQueued || isPreview || isEditing) ? 1.5 : 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    selection = isEditing ? nil : target
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 9))
                        .foregroundStyle(isEditing ? ui.accent : ui.dim)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help("Open clip settings in the Show Deck detail pane")
            }
        } else {
            Button {
                selection = isEditing ? nil : target
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isEditing ? ui.accent : ui.faint)
                    Text("Load / Assign")
                        .font(.system(size: 9))
                        .foregroundStyle(isEditing ? ui.accent : ui.faint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isEditing ? ui.accent.opacity(0.10) : ui.chassis.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(isEditing ? ui.accent : ui.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Assign a file or pane in the Show Deck detail pane")
        }
    }

    private var cueStackStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("CUES")
                    .font(.system(size: 8.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(ui.accent)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                Button { model.onPrevCue?() } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(ui.dim)
                        .frame(width: 18, height: 18)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Previous cue")

                Button { model.onNextCue?() } label: {
                    CompactLabel(title: "Next", systemImage: "play.fill", spacing: 3, iconFont: .system(size: 8))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ui.accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.accent.opacity(0.85), lineWidth: 1))
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Advance to next cue (Space while Deck is focused)")

                Button { model.onCaptureCue?(nil, 1.0) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(ui.text)
                        .frame(width: 18, height: 18)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Capture current pane settings into a new cue")
            }

            if let tr = model.cueStack.activeTransition, model.cueStack.cues.indices.contains(tr.toCueIndex) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(ui.chassis)
                        Rectangle().fill(ui.accent).frame(width: max(2, geo.size.width * tr.progress))
                    }
                }
                .frame(height: 3)
                .clipShape(RoundedRectangle(cornerRadius: 1.5))
            }

            if model.cueStack.cues.isEmpty {
                Text("Click + to capture live settings as Cue 1 (or run: krm cue capture)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(ui.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.cueStack.cues.enumerated()), id: \.element.id) { idx, cue in
                            cueRow(index: idx, cue: cue)
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(ui.raised)
    }

    private func cueRow(index: Int, cue: CueItem) -> some View {
        let isCurrent = model.cueStack.currentIndex == index
        let isFading = model.cueStack.activeTransition?.toCueIndex == index
        return HStack(spacing: 4) {
            Button { model.onGoCue?(index) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("#\(cue.number)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(isCurrent ? ui.accent : ui.dim)
                        Text(cue.name)
                            .font(.system(size: 10, weight: isCurrent ? .semibold : .medium))
                            .foregroundStyle(ui.text)
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.1fs", cue.fadeSeconds))
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundStyle(isFading ? ui.accent : ui.faint)
                    }
                    HStack(spacing: 4) {
                        Text("\(cue.targets.count)p")
                            .font(.system(size: 8))
                            .foregroundStyle(ui.dim)
                        if let col = cue.deckColumn {
                            Text("C\(col + 1)")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(ui.catVideo)
                        }
                        if let delay = cue.autoFollowSeconds {
                            Text(String(format: "⏱%.1fs", delay))
                                .font(.system(size: 8))
                                .foregroundStyle(ui.secondaryAccent)
                        }
                        if let trig = cue.followTrigger {
                            Text("⚡\(trig.op.label)\(String(format: "%.2f", trig.threshold))")
                                .font(.system(size: 8))
                                .foregroundStyle(ui.catLiveIO)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(isCurrent ? ui.accent.opacity(0.16) : ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(isCurrent ? ui.accent : ui.line, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                let target = DeckSelection.cue(cue.id)
                selection = (selection == target) ? nil : target
            } label: {
                let isEditing = selection == .cue(cue.id)
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 8.5))
                    .foregroundStyle(isEditing ? ui.accent : ui.dim)
                    .frame(width: 18, height: 24)
            }
            .buttonStyle(.plain)
            .help("Open cue settings in the Show Deck detail pane")
        }
    }

    @ViewBuilder
    private func detailPane(for target: DeckSelection) -> some View {
        switch target {
        case .clip(let layer, let column):
            clipDetailPane(layer: layer, column: column)
        case .cue(let id):
            if let idx = model.cueStack.cues.firstIndex(where: { $0.id == id }) {
                cueDetailPane(index: idx, cue: model.cueStack.cues[idx])
            } else {
                emptyDetailPane(title: "DETAIL", message: "Item no longer exists.")
            }
        }
    }

    private func emptyDetailPane(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            detailHeader(title: title, subtitle: nil, stripe: ui.line)
            Rectangle().fill(ui.line).frame(height: 1)
            Text(message).font(.system(size: 10)).foregroundStyle(ui.dim).padding(10)
            Spacer()
        }
        .background(ui.panel)
    }

    private func detailHeader(title: String, subtitle: String?, stripe: Color) -> some View {
        HStack(spacing: 6) {
            Rectangle().fill(stripe).frame(width: 3, height: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(ui.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(ui.dim)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button { selection = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(ui.dim)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close detail pane")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ui.raised)
    }

    private func clipDetailPane(layer: Int, column: Int) -> some View {
        let clip = model.state.clip(layer: layer, column: column)
        let stripe = clip.map { ui.patchbayCategoryColor(forKind: $0.kind) } ?? ui.catVideo
        return VStack(alignment: .leading, spacing: 0) {
            detailHeader(title: "CLIP  L\(layer + 1)·C\(column + 1)", subtitle: clip?.title ?? "Empty slot", stripe: stripe)
            Rectangle().fill(ui.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let clip {
                        InlineChooser(
                            label: "Quantize",
                            options: LaunchQuantization.allCases.map { ($0.rawValue, $0.label) },
                            selected: clip.quantize.rawValue,
                            tint: stripe
                        ) { raw in
                            if let q = LaunchQuantization(rawValue: raw) {
                                var next = clip
                                next.quantize = q
                                model.onUpdateClip?(layer, column, next)
                            }
                        }
                        .font(.system(size: 10.5))

                        InlineChooser(
                            label: "Autopilot",
                            options: ClipAutopilot.allCases.map { ($0.rawValue, $0.label) },
                            selected: clip.autopilot.rawValue,
                            tint: ui.secondaryAccent
                        ) { raw in
                            if let a = ClipAutopilot(rawValue: raw) {
                                var next = clip
                                next.autopilot = a
                                model.onUpdateClip?(layer, column, next)
                            }
                        }
                        .font(.system(size: 10.5))

                        let beatChoices = [2, 4, 8, 16, 32]
                        let curBeatInt = Int(clampingRounded: clip.targetBeats, to: 1...9999)
                        let beatOptions: [(String, String)] = [("off", "Off")] + (
                            beatChoices.contains(curBeatInt) ? beatChoices : (beatChoices + [curBeatInt]).sorted()
                        ).map { ("\($0)", "\($0) Beats") }
                        InlineChooser(
                            label: "Beat-Sync",
                            options: beatOptions,
                            selected: clip.beatSync ? "\(curBeatInt)" : "off",
                            tint: ui.catAudio
                        ) { raw in
                            var next = clip
                            if raw == "off" {
                                next.beatSync = false
                            } else if let b = Int(raw) {
                                next.beatSync = true
                                next.targetBeats = Double(b)
                            }
                            model.onUpdateClip?(layer, column, next)
                        }
                        .font(.system(size: 10.5))

                        if !clip.beatSync && clip.autopilot != .off {
                            let targetOptions = (beatChoices.contains(curBeatInt) ? beatChoices : (beatChoices + [curBeatInt]).sorted())
                                .map { ("\($0)", "\($0) Beats") }
                            InlineChooser(
                                label: "Length",
                                options: targetOptions,
                                selected: "\(curBeatInt)",
                                tint: ui.secondaryAccent
                            ) { raw in
                                if let b = Int(raw) {
                                    var next = clip
                                    next.targetBeats = Double(b)
                                    model.onUpdateClip?(layer, column, next)
                                }
                            }
                            .font(.system(size: 10.5))
                        }

                        Rectangle().fill(ui.line).frame(height: 1)

                        HStack(spacing: 6) {
                            DeckPillButton(title: "Launch", icon: "play.fill", active: true, activeTint: ui.accent, help: "Launch this clip on the Deck layer") {
                                model.onLaunchClip?(layer, column)
                            }
                            DeckPillButton(title: "Replace File…", help: "Choose another media or shader file for this slot") {
                                model.onAssignFile?(layer, column)
                            }
                        }

                        if !model.availablePanes.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Or switch to pane").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                                ForEach(model.availablePanes, id: \.self) { name in
                                    Button {
                                        model.onAssignPane?(layer, column, name)
                                    } label: {
                                        HStack {
                                            Text(name).font(.system(size: 10)).foregroundStyle(ui.text).lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 6).padding(.vertical, 3)
                                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        Button {
                            selection = nil
                            model.onUpdateClip?(layer, column, nil)
                        } label: {
                            CompactLabel(title: "Clear Clip", systemImage: "trash", iconFont: .system(size: 9))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color(.sRGB, red: 0.96, green: 0.35, blue: 0.35))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .frame(maxWidth: .infinity)
                                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Clear clip from this slot")
                    } else {
                        DeckPillButton(title: "Choose Media / Shader File…", icon: "folder", active: true, activeTint: ui.catVideo, help: "Assign a media or shader file to this empty slot") {
                            model.onAssignFile?(layer, column)
                        }
                        if !model.availablePanes.isEmpty {
                            Text("Or use open pane").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                            ForEach(model.availablePanes, id: \.self) { name in
                                Button {
                                    model.onAssignPane?(layer, column, name)
                                } label: {
                                    HStack {
                                        Text(name).font(.system(size: 10.5)).foregroundStyle(ui.text).lineLimit(1)
                                        Spacer()
                                        Image(systemName: "arrow.right").font(.system(size: 8.5)).foregroundStyle(ui.dim)
                                    }
                                    .padding(.horizontal, 7).padding(.vertical, 4)
                                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .background(ui.panel)
    }

    private func cueDetailPane(index: Int, cue: CueItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            detailHeader(title: "CUE #\(cue.number)", subtitle: "\(cue.targets.count) captured params", stripe: ui.accent)
            Rectangle().fill(ui.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Name").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                        TextField("", text: Binding(
                            get: { cue.name },
                            set: { val in var next = cue; next.name = val; model.onUpdateCue?(index, next) }
                        ), prompt: Text("Cue name").foregroundStyle(ui.faint))
                        .labelsHidden()
                        .font(.system(size: 11))
                        .textFieldStyle(LineFieldStyle())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Crossfade").font(.system(size: 10)).foregroundStyle(ui.dim)
                            Spacer()
                            Text(cue.fadeSeconds <= 0.01 ? "Cut" : String(format: "%.2fs", cue.fadeSeconds))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(ui.text)
                        }
                        ThinSlider(
                            value: cue.fadeSeconds,
                            range: 0...15,
                            tint: ui.accent,
                            onReset: { var next = cue; next.fadeSeconds = 1.0; model.onUpdateCue?(index, next) }
                        ) { val, _ in
                            var next = cue; next.fadeSeconds = val; model.onUpdateCue?(index, next)
                        }
                        HStack(spacing: 4) {
                            ForEach([0.0, 0.5, 1.0, 2.0, 4.0], id: \.self) { sec in
                                DeckPillButton(
                                    title: sec == 0 ? "Cut" : String(format: "%.1fs", sec),
                                    active: abs(cue.fadeSeconds - sec) < 0.05
                                ) {
                                    var next = cue; next.fadeSeconds = sec; model.onUpdateCue?(index, next)
                                }
                            }
                        }
                    }

                    let colOptions: [(String, String)] = [("none", "None")] + (0..<model.state.columns).map { ("\($0)", "Col \($0 + 1)") }
                    InlineChooser(
                        label: "Deck Column",
                        options: colOptions,
                        selected: cue.deckColumn.map { "\($0)" } ?? "none",
                        tint: ui.catVideo
                    ) { raw in
                        var next = cue
                        next.deckColumn = (raw == "none") ? nil : Int(raw)
                        model.onUpdateCue?(index, next)
                    }
                    .font(.system(size: 10.5))

                    let presets = [1.0, 2.0, 4.0, 8.0, 16.0]
                    let selectedAuto = cue.autoFollowSeconds.map { String(format: "%.1f", $0) } ?? "off"
                    let allDelays = (cue.autoFollowSeconds.map { d in presets.contains { abs($0 - d) < 0.05 } ? presets : (presets + [d]).sorted() } ?? presets)
                    let autoOptions: [(String, String)] = [("off", "Off")] + allDelays.map {
                        (String(format: "%.1f", $0), String(format: $0 == floor($0) ? "%.0fs" : "%.1fs", $0))
                    }
                    InlineChooser(
                        label: "Auto-Follow",
                        options: autoOptions,
                        selected: selectedAuto,
                        tint: ui.secondaryAccent
                    ) { raw in
                        var next = cue
                        next.autoFollowSeconds = (raw == "off") ? nil : Double(raw)
                        model.onUpdateCue?(index, next)
                    }
                    .font(.system(size: 10.5))

                    Rectangle().fill(ui.line).frame(height: 1)

                    detailRow("Bus Trigger") {
                        CheckBox(isOn: cue.followTrigger != nil, tint: ui.catLiveIO) {
                            var next = cue
                            if cue.followTrigger == nil {
                                let src = model.busSources.first?.address ?? "/time/clock/beat"
                                next.followTrigger = CueFollowTrigger(address: src, op: .crossUp, threshold: 0.5)
                            } else {
                                next.followTrigger = nil
                            }
                            model.onUpdateCue?(index, next)
                        }
                    }

                    if let trig = cue.followTrigger {
                        let baseList = model.busSources.isEmpty
                            ? [InspectorModel.Source(address: "/time/clock/beat", label: "clock · beat")]
                            : model.busSources
                        let sourceList = baseList.contains(where: { $0.address == trig.address })
                            ? baseList
                            : baseList + [InspectorModel.Source(address: trig.address, label: trig.address)]
                        InlineChooser(
                            label: "Source",
                            options: sourceList.map { ($0.address, $0.label) },
                            selected: trig.address,
                            tint: ui.catLiveIO
                        ) { addr in
                            var next = cue
                            next.followTrigger?.address = addr
                            model.onUpdateCue?(index, next)
                        }
                        .font(.system(size: 10.5))

                        InlineChooser(
                            label: "Operator",
                            options: CueFollowOp.allCases.map { ($0.rawValue, $0.label) },
                            selected: trig.op.rawValue,
                            tint: ui.catLiveIO
                        ) { raw in
                            if let op = CueFollowOp(rawValue: raw) {
                                var next = cue
                                next.followTrigger?.op = op
                                model.onUpdateCue?(index, next)
                            }
                        }
                        .font(.system(size: 10.5))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("Threshold").font(.system(size: 10)).foregroundStyle(ui.dim)
                                Spacer()
                                Text(String(format: "%.2f", trig.threshold))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(ui.text)
                            }
                            ThinSlider(
                                value: trig.threshold,
                                range: 0...1,
                                tint: ui.catLiveIO,
                                onReset: { var next = cue; next.followTrigger?.threshold = 0.5; model.onUpdateCue?(index, next) }
                            ) { val, _ in
                                var next = cue; next.followTrigger?.threshold = val; model.onUpdateCue?(index, next)
                            }
                        }
                    }

                    Rectangle().fill(ui.line).frame(height: 1)

                    HStack(spacing: 6) {
                        DeckPillButton(title: "Go Cue", icon: "play.fill", active: true, activeTint: ui.accent, help: "Trigger this cue now") {
                            model.onGoCue?(index)
                        }
                        Spacer()
                        Button {
                            selection = nil
                            model.onUpdateCue?(index, nil)
                        } label: {
                            CompactLabel(title: "Delete", systemImage: "trash", iconFont: .system(size: 9))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color(.sRGB, red: 0.96, green: 0.35, blue: 0.35))
                                .padding(.horizontal, 8).padding(.vertical, 3.5)
                                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Delete this cue")
                    }
                }
                .padding(10)
            }
        }
        .background(ui.panel)
    }

    private func detailRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title).font(.system(size: 10)).foregroundStyle(ui.dim)
            Spacer()
            control()
        }
    }

    private var monitorStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            monitorBox(title: "PROGRAM", image: model.programPreview, borderTint: ui.accent) {
                Button {
                    model.onSendProgramToOutput?()
                } label: {
                    CompactLabel(title: model.programOnOutput ? "On Air" : "Output", systemImage: "display", spacing: 3, iconFont: .system(size: 8.5))
                        .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(model.programOnOutput ? ui.catLiveIO : ui.dim)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(model.programOnOutput ? ui.catLiveIO : ui.line, lineWidth: 1))
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Send Show Deck Program mix to the external Output window")
            }

            monitorBox(title: "PREVIEW", image: model.previewMonitor, borderTint: ui.catLiveIO) {
                EmptyView()
            }
        }
        .padding(8)
        .background(ui.raised)
    }

    private func monitorBox<Trailing: View>(
        title: String,
        image: NSImage?,
        borderTint: Color,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 8.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(borderTint)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                trailing()
            }
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Rectangle()
                        .fill(Color.black)
                        .overlay {
                            Text("Black")
                                .font(.system(size: 9))
                                .foregroundStyle(ui.faint)
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .overlay(Rectangle().stroke(borderTint.opacity(0.45), lineWidth: 1))
        }
    }
}

/// Draggable vertical column divider for Show Deck sections backed by AppKit tracking/cursor rects.
private struct DeckResizeDivider: View {
    @Binding var width: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat
    /// +1 when the bound pane sits to the left of the divider, -1 when it sits to the right.
    let direction: CGFloat

    @Environment(\.ui) private var ui

    var body: some View {
        DeckDividerRepresentable(
            width: $width,
            minWidth: minWidth,
            maxWidth: maxWidth,
            defaultWidth: defaultWidth,
            direction: direction,
            lineColor: NSColor(ui.line),
            accentColor: NSColor(ui.accent)
        )
        .frame(width: 6)
        .frame(maxHeight: .infinity)
        .help("Drag to resize column (double-click to reset)")
    }
}

private struct DeckDividerRepresentable: NSViewRepresentable {
    @Binding var width: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat
    let direction: CGFloat
    let lineColor: NSColor
    let accentColor: NSColor

    func makeNSView(context: Context) -> DividerNSView {
        let view = DividerNSView()
        updateCallbacks(on: view)
        return view
    }

    func updateNSView(_ nsView: DividerNSView, context: Context) {
        updateCallbacks(on: nsView)
        nsView.lineColor = lineColor
        nsView.accentColor = accentColor
        nsView.updateAppearance()
    }

    private func updateCallbacks(on view: DividerNSView) {
        view.currentWidth = { width }
        view.onResize = { next in
            width = min(max(next, minWidth), max(minWidth, maxWidth))
        }
        view.onReset = {
            width = min(max(defaultWidth, minWidth), max(minWidth, maxWidth))
        }
        view.direction = direction
    }

    @MainActor
    final class DividerNSView: NSView {
        var currentWidth: (() -> CGFloat)?
        var onResize: ((CGFloat) -> Void)?
        var onReset: (() -> Void)?
        var direction: CGFloat = 1
        var lineColor: NSColor = .separatorColor
        var accentColor: NSColor = .controlAccentColor

        private let bar = NSView()
        private var hovered = false
        private var dragging = false
        private var dragStartX: CGFloat = 0
        private var dragStartWidth: CGFloat = 0
        private var tracker: NSTrackingArea?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            bar.wantsLayer = true
            addSubview(bar)
            updateAppearance()
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracker { removeTrackingArea(tracker) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracker = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func cursorUpdate(with event: NSEvent) {
            NSCursor.resizeLeftRight.set()
        }

        override func mouseEntered(with event: NSEvent) {
            hovered = true
            updateAppearance()
            NSCursor.resizeLeftRight.set()
        }

        override func mouseExited(with event: NSEvent) {
            hovered = false
            updateAppearance()
            if !dragging { NSCursor.arrow.set() }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onReset?()
                return
            }
            dragging = true
            dragStartX = event.locationInWindow.x
            dragStartWidth = currentWidth?() ?? 220
            updateAppearance()
            NSCursor.resizeLeftRight.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard dragging else { return }
            let delta = event.locationInWindow.x - dragStartX
            onResize?(dragStartWidth + delta * direction)
            NSCursor.resizeLeftRight.set()
        }

        override func mouseUp(with event: NSEvent) {
            dragging = false
            updateAppearance()
            if !hovered { NSCursor.arrow.set() }
        }

        override func layout() {
            super.layout()
            let active = hovered || dragging
            let w: CGFloat = active ? 2 : 1
            bar.frame = NSRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
            window?.invalidateCursorRects(for: self)
        }

        func updateAppearance() {
            let active = hovered || dragging
            bar.layer?.backgroundColor = (active ? accentColor : lineColor).cgColor
            let w: CGFloat = active ? 2 : 1
            bar.frame = NSRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
        }
    }
}

struct DeckPillButton: View {
    let title: String
    var icon: String? = nil
    var active = false
    var activeTint: Color? = nil
    var help: String = ""
    let action: () -> Void
    @Environment(\.ui) private var ui

    var body: some View {
        let tint = activeTint ?? ui.accent
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 9)) }
                if icon == nil || !ui.compactMode {
                    Text(title)
                        .font(.system(size: 10, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                }
            }
            .accessibilityLabel(title)
            .foregroundStyle(active ? ui.text : ui.dim)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background((active ? tint.opacity(0.22) : ui.chassis), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(active ? tint : ui.line, lineWidth: 1))
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
