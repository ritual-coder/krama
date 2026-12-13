import AppKit
import KramaCore
import SwiftUI

/// Interactive Show Deck Timeline view (`KRAMA_SPEC.md` Phase 11.1):
/// multi-track automation lanes driving any Bus address, draggable Lumit-style cubic Bezier
/// keyframe handles, and ossia-score-style conditional/interactive Bus trigger wait gates.
struct TimelineView: View {
    @Bindable var model: ShowDeckModel

    @State private var pixelsPerSecond: CGFloat = 44
    @State private var selection: TimelineSelection? = nil
    @State private var selectedKeyframes: Set<KeyframeRef> = []
    @State private var marqueeOrigin: CGPoint? = nil
    @State private var marqueeRect: CGRect? = nil
    @State private var durationText: String = "32"
    @FocusState private var durationFieldFocused: Bool
    @State private var showCustomTrackSheet = false
    @State private var customTrackAddress = "/macro/a"
    @State private var customTrackName = ""
    @State private var customTrackMin = 0.0
    @State private var customTrackMax = 1.0
    @State private var dragStartKeyframe: (id: UUID, time: Double, value: Double)? = nil
    @State private var dragStartMultiKeyframes: [KeyframeRef: (time: Double, value: Double)] = [:]
    @State private var dragStartHandle: (id: UUID, isOut: Bool, handle: BezierHandle)? = nil
    @State private var dragStartTriggerTime: (id: UUID, time: Double)? = nil

    private var ui: UIColors { model.ui }
    private var timeline: TimelineState { model.timeline }

    private let trackHeaderWidth: CGFloat = 198
    private let rulerHeight: CGFloat = 26
    private let laneHeight: CGFloat = 74

    struct KeyframeRef: Hashable {
        let trackID: UUID
        let keyframeID: UUID
    }

    enum TimelineSelection: Equatable {
        case keyframe(trackID: UUID, keyframeID: UUID)
        case trigger(UUID)
    }

    private var hasInspectorSelection: Bool {
        selection != nil || selectedKeyframes.count > 1
    }

    var body: some View {
        VStack(spacing: 0) {
            transportBar
            Rectangle().fill(ui.line).frame(height: 1)
            HStack(spacing: 0) {
                if timeline.tracks.isEmpty && timeline.triggers.isEmpty {
                    emptyState
                } else {
                    tracksAndCanvas
                }
                if hasInspectorSelection {
                    Rectangle().fill(ui.line).frame(width: 1)
                    inspectorPane
                        .frame(width: 244)
                }
            }
        }
        .background(ui.chassis)
        .popover(isPresented: $showCustomTrackSheet, arrowEdge: .bottom) {
            customTrackPopover
        }
    }

    // MARK: - Transport & Controls Bar

    private var transportBar: some View {
        HStack(spacing: 6) {
            // Jump to Start (0s)
            Button {
                model.onTimelineSeek?(0)
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ui.dim)
                    .frame(width: 22, height: 22)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Jump to Start (0.0s)")

            // Play / Pause
            Button {
                model.onTimelinePlayPause?(!timeline.isPlaying)
            } label: {
                Image(systemName: timeline.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(timeline.isPlaying ? ui.accent : ui.text)
                    .frame(width: 24, height: 22)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(timeline.isPlaying ? ui.accent.opacity(0.6) : ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(timeline.isPlaying ? "Pause Timeline" : "Play Timeline")

            // Stop (keeps playhead at current position; finalizes active recording)
            Button {
                model.onTimelineStop?()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(ui.dim)
                    .frame(width: 22, height: 22)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Stop playback at current playhead")

            // Live Gesture Record (●) — auto-starts playback & simplifies to Bezier curves on stop
            Button {
                model.onTimelineToggleRecord?(!timeline.isRecording)
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(timeline.isRecording ? Color.white : ui.statusDanger)
                        .frame(width: 7, height: 7)
                    if timeline.isRecording {
                        Text("REC")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                }
                .padding(.horizontal, timeline.isRecording ? 6 : 0)
                .frame(minWidth: 22)
                .frame(height: 22)
                .background(timeline.isRecording ? ui.statusDanger : ui.panel, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(timeline.isRecording ? ui.statusDanger : ui.statusDanger.opacity(0.55), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(timeline.isRecording
                  ? "Stop recording & fit smooth Bezier curves (\(timeline.activeTakeSampleCount) samples captured)"
                  : "Record live parameter gestures (Inspector, Control Surface, MIDI, OSC, Macros) into Bezier curves")

            // Record mode toggle (Overdub / Replace)
            Button {
                mutateTimeline { $0.recordMode = ($0.recordMode == .overdub ? .replace : .overdub) }
            } label: {
                Text(timeline.recordMode.label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(timeline.isRecording ? ui.statusDanger : ui.dim)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(timeline.isRecording ? ui.statusDanger.opacity(0.55) : ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(timeline.recordMode == .overdub
                  ? "Overdub: merge newly moved parameters with existing keyframes (click to switch to Replace)"
                  : "Replace: overwrite existing keyframes along the recorded time span (click to switch to Overdub)")

            if timeline.canUndoRecordingTake {
                Button {
                    model.onTimelineUndoTake?()
                } label: {
                    Label("Undo Take", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(ui.statusWarning)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusWarning.opacity(0.55), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Revert tracks to before the last recorded gesture take")
            }

            // Jump to End (duration)
            Button {
                model.onTimelineSeek?(timeline.duration)
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ui.dim)
                    .frame(width: 22, height: 22)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Jump to End")

            // Loop toggle
            Button {
                mutateTimeline { $0.loop.toggle() }
            } label: {
                Image(systemName: "repeat")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(timeline.loop ? ui.accent : ui.dim)
                    .frame(width: 22, height: 22)
                    .background(timeline.loop ? ui.accent.opacity(0.14) : ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(timeline.loop ? ui.accent.opacity(0.6) : ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Toggle Timeline Loop")

            // Timecode readout
            Text(String(format: "%.2fs / %.1fs", timeline.playhead, timeline.duration))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(ui.text)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))

            // Speed cycle
            Menu {
                ForEach([0.25, 0.5, 1.0, 1.5, 2.0], id: \.self) { spd in
                    Button(String(format: "%.2g×", spd)) {
                        mutateTimeline { $0.speed = spd }
                    }
                }
            } label: {
                Text(String(format: "%.2g×", timeline.speed))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Timeline Playback Speed")

            // Editable numeric duration + quick presets
            HStack(spacing: 3) {
                Text("Len")
                    .font(.system(size: 10))
                    .foregroundStyle(ui.dim)
                TextField("32", text: $durationText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(ui.text)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 42)
                    .focused($durationFieldFocused)
                    .onAppear { durationText = formatDuration(timeline.duration) }
                    .onChange(of: timeline.duration) { _, newDur in
                        if !durationFieldFocused { durationText = formatDuration(newDur) }
                    }
                    .onChange(of: durationFieldFocused) { _, focused in
                        if !focused { commitDurationText() }
                    }
                    .onSubmit {
                        commitDurationText()
                        durationFieldFocused = false
                    }
                Text("s")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.dim)
                Menu {
                    ForEach([8.0, 16.0, 32.0, 60.0, 120.0, 300.0, 600.0], id: \.self) { dur in
                        Button("\(Int(dur))s") {
                            applyDuration(dur)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(ui.dim)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(durationFieldFocused ? ui.accent : ui.line, lineWidth: 1))
            .help("Enter any timeline length in seconds (1–3600s) and press Return")

            Rectangle().fill(ui.line).frame(width: 1, height: 14)

            // Add Track menu (node params, macros, or custom bus address)
            Menu {
                if !model.nodeSnapshots.isEmpty {
                    ForEach(model.nodeSnapshots, id: \.name) { snap in
                        let numericParams = snap.specs.filter {
                            if case .number = $0.kind { return true }
                            return false
                        }
                        if !numericParams.isEmpty {
                            Menu(snap.name) {
                                ForEach(numericParams, id: \.name) { spec in
                                    Button(spec.name) {
                                        let addr = "/node/\(snap.name)/\(spec.name)"
                                        let (lo, hi): (Double, Double) = {
                                            if case .number(let r) = spec.kind { return (r.lowerBound, r.upperBound) }
                                            return (0, 1)
                                        }()
                                        model.onTimelineAddTrack?(addr, "\(snap.name).\(spec.name)", lo, hi)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                }
                Menu("Macros") {
                    ForEach(["a", "b", "c", "d"], id: \.self) { m in
                        Button("/macro/\(m)") {
                            model.onTimelineAddTrack?("/macro/\(m)", "macro.\(m)", 0, 1)
                        }
                    }
                }
                Divider()
                Button("Custom Bus Address…") {
                    showCustomTrackSheet = true
                }
            } label: {
                Label("Track", systemImage: "plus")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ui.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Add a Bezier automation track targeting any Bus address")

            // Add Bus Trigger Gate at current playhead
            Button {
                addTriggerAtPlayhead()
            } label: {
                Label("Bus Wait", systemImage: "bolt.horizontal.circle")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ui.statusWarning)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusWarning.opacity(0.55), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Add a conditional/interactive Bus trigger gate at the playhead")

            // Open TimelineNode tile on Canvas
            Button {
                model.onTimelineOpenNode?()
            } label: {
                Label("Node", systemImage: "rectangle.badge.plus")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ui.dim)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Add a TimelineNode tile to the Canvas / Patchbay")

            // Active interactive Bus wait banner + Continue button
            if model.clockSource != .internal {
                Menu {
                    ForEach(ClockSource.allCases, id: \.self) { src in
                        Button(src.label) { model.onClockSourceChange?(src) }
                    }
                    Divider()
                    Button(model.clockLockTimeline ? "Unlock Timeline from Clock" : "Lock Timeline to Clock") {
                        model.onClockToggleLock?()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.clockLocked ? ui.statusSuccess : ui.statusWarning)
                            .frame(width: 6, height: 6)
                        Text(model.clockSource.isTimecode
                             ? "\(model.clockSource.shortLabel) \(model.clockTimecode)"
                             : "SYNC \(model.clockSource.shortLabel)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(model.clockLocked ? ui.statusSuccess : ui.statusWarning)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background((model.clockLocked ? ui.statusSuccess : ui.statusWarning).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke((model.clockLocked ? ui.statusSuccess : ui.statusWarning).opacity(0.6), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(model.clockStatus)
            }

            if let wait = timeline.activeWaitingTrigger {
                HStack(spacing: 6) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 10, weight: .bold))
                    Text("Waiting: \(wait.name) (\(wait.condition.address) \(wait.condition.op.label) \(String(format: "%.2f", wait.condition.threshold)))")
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Button("Continue") {
                        model.onTimelineReleaseWait?()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(ui.statusWarning, in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(Color.black)
                    .buttonStyle(.plain)
                }
                .foregroundStyle(ui.statusWarning)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(ui.statusWarning.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.statusWarning.opacity(0.7), lineWidth: 1))
            }

            Spacer()

            // Horizontal zoom
            HStack(spacing: 4) {
                Button { pixelsPerSecond = max(14, pixelsPerSecond * 0.8) } label: {
                    Image(systemName: "minus.magnifyingglass").font(.system(size: 10)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
                Text("\(Int(pixelsPerSecond))px/s")
                    .font(.system(size: 9.5, design: .monospaced)).foregroundStyle(ui.dim).frame(width: 44)
                Button { pixelsPerSecond = min(180, pixelsPerSecond * 1.25) } label: {
                    Image(systemName: "plus.magnifyingglass").font(.system(size: 10)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(ui.raised)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 26))
                .foregroundStyle(ui.dim)
            Text("No Timeline Tracks Yet")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(ui.text)
            Text("Add a Track for any node setting or Bus address to animate with Bezier curves, or add a Bus Wait gate to pause until an audio/MIDI/OSC trigger fires.")
                .font(.system(size: 10.5))
                .foregroundStyle(ui.dim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 8) {
                Button {
                    model.onTimelineAddTrack?("/macro/a", "macro.a", 0, 1)
                } label: {
                    Label("Add /macro/a Track", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(ui.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(ui.accent)
                }
                .buttonStyle(.plain)

                Button {
                    addTriggerAtPlayhead()
                } label: {
                    Label("Add Bus Wait Gate", systemImage: "bolt.horizontal.circle")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(ui.statusWarning.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(ui.statusWarning)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tracks + Scrollable Curve Canvas

    private var tracksAndCanvas: some View {
        let canvasW = max(540, CGFloat(timeline.duration) * pixelsPerSecond + 40)

        return HStack(spacing: 0) {
            // Left fixed track header column
            VStack(spacing: 0) {
                HStack {
                    Text("TRACKS (\(timeline.tracks.count))")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.dim)
                    Spacer()
                    Text("\(timeline.triggers.count) gates")
                        .font(.system(size: 9))
                        .foregroundStyle(ui.statusWarning.opacity(0.85))
                }
                .padding(.horizontal, 8)
                .frame(height: rulerHeight)
                .background(ui.raised)
                Rectangle().fill(ui.line).frame(height: 1)

                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(timeline.tracks) { track in
                            trackHeaderRow(track)
                            Rectangle().fill(ui.line).frame(height: 1)
                        }
                    }
                }
            }
            .frame(width: trackHeaderWidth)
            .background(ui.panel)

            Rectangle().fill(ui.line).frame(width: 1)

            // Right horizontally scrollable ruler + lanes
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        timeRuler(width: canvasW)
                        Rectangle().fill(ui.line).frame(height: 1)
                        lanesArea(width: canvasW)
                    }

                    // Global trigger gate vertical lines + Playhead overlay
                    let totalH = rulerHeight + 1 + max(120, CGFloat(timeline.tracks.count) * (laneHeight + 1))
                    ForEach(timeline.triggers) { trig in
                        let tx = timeToX(trig.time)
                        let isSelected = (selection == .trigger(trig.id))
                        let isWaiting = (timeline.waitingTriggerID == trig.id)
                        Rectangle()
                            .fill(
                                !trig.enabled ? ui.dim.opacity(0.3)
                                    : (isWaiting ? ui.statusDanger : (isSelected ? ui.accent : ui.statusWarning))
                            )
                            .frame(width: isWaiting || isSelected ? 2 : 1.2, height: totalH - rulerHeight)
                            .offset(x: tx - 0.5, y: rulerHeight)
                            .allowsHitTesting(false)
                    }

                    // Playhead vertical line
                    let phX = timeToX(timeline.playhead)
                    Rectangle()
                        .fill(ui.accent)
                        .frame(width: 1.8, height: totalH)
                        .offset(x: phX - 0.9, y: 0)
                        .allowsHitTesting(false)
                }
                .frame(width: canvasW, alignment: .topLeading)
            }
        }
    }

    /// Multi-track curve lanes area supporting `⌘ + drag` marquee multi-keyframe selection and right-click smoothing.
    private func lanesArea(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(timeline.tracks) { track in
                    curveLane(track: track, width: width)
                    Rectangle().fill(ui.line).frame(height: 1)
                }
                if timeline.tracks.isEmpty {
                    Rectangle()
                        .fill(Color.clear)
                        .frame(width: width, height: 120)
                }
            }

            if let rect = marqueeRect {
                Rectangle()
                    .fill(ui.accent.opacity(0.16))
                    .overlay(Rectangle().stroke(ui.accent, style: StrokeStyle(lineWidth: 1, dash: [4, 2])))
                    .frame(width: max(1, rect.width), height: max(1, rect.height))
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 3)
                .onChanged { val in
                    let cmdHeld = NSEvent.modifierFlags.contains(.command)
                    guard cmdHeld || marqueeOrigin != nil else { return }
                    let origin = marqueeOrigin ?? val.startLocation
                    if marqueeOrigin == nil { marqueeOrigin = origin }
                    let rect = CGRect(
                        x: min(origin.x, val.location.x),
                        y: min(origin.y, val.location.y),
                        width: abs(val.location.x - origin.x),
                        height: abs(val.location.y - origin.y)
                    )
                    marqueeRect = rect
                    updateSelection(forMarquee: rect)
                }
                .onEnded { _ in
                    marqueeOrigin = nil
                    marqueeRect = nil
                }
        )
        .contextMenu {
            if selectedKeyframes.count > 1 {
                multiKeyframeContextMenuItems
            } else if case .keyframe(let tid, let kid) = selection,
                      let tr = timeline.tracks.first(where: { $0.id == tid }),
                      let kf = tr.keyframes.first(where: { $0.id == kid }) {
                singleKeyframeContextMenuItems(track: tr, kf: kf)
            }
        }
    }

    private func trackHeaderRow(_ track: TimelineTrack) -> some View {
        let swatch = swiftUIColor(track.colorHex)
        let curVal = model.timelineCurrentValues[track.address] ?? track.evaluate(at: timeline.playhead)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(swatch).frame(width: 7, height: 7)
                Text(track.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(track.muted ? ui.dim : ui.text)
                    .lineLimit(1)
                Spacer()
                if let v = curVal {
                    Text(String(format: "%.2f", v))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(swatch)
                }
            }

            Text(track.address)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(ui.dim)
                .lineLimit(1)

            HStack(spacing: 4) {
                Button {
                    addKeyframeAtPlayhead(trackID: track.id)
                } label: {
                    Text("+ Key")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(ui.raised, in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(ui.text)
                }
                .buttonStyle(.plain)
                .help("Insert keyframe at current playhead")

                let isArmed = timeline.armedTracks.contains(track.id)
                Button {
                    mutateTimeline { $0.toggleArm(trackID: track.id) }
                } label: {
                    Text("R")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 16)
                        .background(isArmed ? ui.statusDanger.opacity(0.28) : ui.raised, in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(isArmed ? ui.statusDanger : ui.dim)
                }
                .buttonStyle(.plain)
                .help(isArmed
                      ? "Armed for recording (click to disarm; when no tracks are armed, all moved params auto-record)"
                      : "Arm only this track for recording")

                Button {
                    mutateTrack(track.id) { $0.muted.toggle() }
                } label: {
                    Text("M")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 16)
                        .background(track.muted ? ui.statusDanger.opacity(0.25) : ui.raised, in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(track.muted ? ui.statusDanger : ui.dim)
                }
                .buttonStyle(.plain)

                Button {
                    mutateTrack(track.id) { $0.solo.toggle() }
                } label: {
                    Text("S")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 16)
                        .background(track.solo ? ui.statusWarning.opacity(0.25) : ui.raised, in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(track.solo ? ui.statusWarning : ui.dim)
                }
                .buttonStyle(.plain)

                if track.keyframes.count >= 3 {
                    Button {
                        model.onTimelineSimplifyTrack?(track.id)
                    } label: {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 8.5, weight: .semibold))
                            .frame(width: 18, height: 16)
                            .background(ui.raised, in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(ui.accent)
                    }
                    .buttonStyle(.plain)
                    .help("Simplify keyframes & fit smooth Bezier handles")
                }

                Spacer()

                Button {
                    selectedKeyframes = selectedKeyframes.filter { $0.trackID != track.id }
                    if case .keyframe(let tid, _) = selection, tid == track.id { selection = nil }
                    mutateTimeline { $0.removeTrack(id: track.id) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
                .help("Remove Track")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: laneHeight)
        .background(ui.panel)
    }

    // MARK: - Ruler & Trigger Gate Flags

    private func timeRuler(width: CGFloat) -> some View {
        let stepSec: Double = pixelsPerSecond < 22 ? 4.0 : (pixelsPerSecond < 45 ? 2.0 : 1.0)
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, sz in
                ctx.fill(Path(CGRect(origin: .zero, size: sz)), with: .color(ui.raised))
                var t = 0.0
                while t <= timeline.duration + 0.001 {
                    let x = timeToX(t)
                    var tick = Path()
                    tick.move(to: CGPoint(x: x, y: sz.height - 9))
                    tick.addLine(to: CGPoint(x: x, y: sz.height))
                    ctx.stroke(tick, with: .color(ui.line), lineWidth: 1)
                    let label = Text(String(format: "%.0fs", t))
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(ui.dim)
                    ctx.draw(label, at: CGPoint(x: x + 3, y: 7), anchor: .leading)
                    t += stepSec
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let sec = xToTime(val.location.x)
                        model.onTimelineSeek?(sec)
                    }
            )

            // Playhead triangle cap
            let phX = timeToX(timeline.playhead)
            Path { p in
                p.move(to: CGPoint(x: phX - 5, y: 0))
                p.addLine(to: CGPoint(x: phX + 5, y: 0))
                p.addLine(to: CGPoint(x: phX, y: 8))
                p.closeSubpath()
            }
            .fill(ui.accent)
            .allowsHitTesting(false)

            // Interactive Trigger Gate flags on the ruler
            ForEach(timeline.triggers) { trig in
                let tx = timeToX(trig.time)
                let isSelected = (selection == .trigger(trig.id))
                let isWaiting = (timeline.waitingTriggerID == trig.id)
                HStack(spacing: 3) {
                    Image(systemName: isWaiting ? "hourglass" : "bolt.fill")
                        .font(.system(size: 8, weight: .bold))
                    Text(trig.name)
                        .font(.system(size: 8.5, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(
                    (isWaiting ? ui.statusDanger : (isSelected ? ui.accent : ui.statusWarning))
                        .opacity(trig.enabled ? 0.92 : 0.35),
                    in: RoundedRectangle(cornerRadius: 3)
                )
                .foregroundStyle(Color.black)
                .position(x: max(22, tx), y: rulerHeight - 9)
                .onTapGesture {
                    selectedKeyframes.removeAll()
                    selection = .trigger(trig.id)
                }
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { val in
                            if dragStartTriggerTime?.id != trig.id {
                                dragStartTriggerTime = (trig.id, trig.time)
                                selection = .trigger(trig.id)
                            }
                            let base = dragStartTriggerTime?.time ?? trig.time
                            let nextT = min(max(0, base + Double(val.translation.width / pixelsPerSecond)), timeline.duration)
                            mutateTimeline { st in
                                if let idx = st.triggers.firstIndex(where: { $0.id == trig.id }) {
                                    st.triggers[idx].time = nextT
                                    st.triggers.sort { $0.time < $1.time }
                                }
                            }
                        }
                        .onEnded { _ in dragStartTriggerTime = nil }
                )
            }
        }
        .frame(width: width, height: rulerHeight)
    }

    // MARK: - Bezier Curve Lane with Draggable Keyframes & Tangent Handles

    private func curveLane(track: TimelineTrack, width: CGFloat) -> some View {
        let color = swiftUIColor(track.colorHex)
        let padY: CGFloat = 9
        let usableH = max(16, laneHeight - padY * 2)
        let spanV = max(1e-6, track.maxValue - track.minValue)

        func valueToY(_ v: Double) -> CGFloat {
            let norm = min(max((v - track.minValue) / spanV, 0), 1)
            return padY + usableH * CGFloat(1.0 - norm)
        }
        func yToValue(_ y: CGFloat) -> Double {
            let norm = min(max(1.0 - Double((y - padY) / usableH), 0), 1)
            return track.minValue + norm * spanV
        }

        return ZStack(alignment: .topLeading) {
            // Curve & grid background canvas
            Canvas { ctx, sz in
                ctx.fill(Path(CGRect(origin: .zero, size: sz)), with: .color(ui.chassis.opacity(track.muted ? 0.6 : 1.0)))

                // Midline guide
                var mid = Path()
                mid.move(to: CGPoint(x: 0, y: sz.height * 0.5))
                mid.addLine(to: CGPoint(x: sz.width, y: sz.height * 0.5))
                ctx.stroke(mid, with: .color(ui.line.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                // Vertical time grid
                let stepSec: Double = pixelsPerSecond < 22 ? 4.0 : (pixelsPerSecond < 45 ? 2.0 : 1.0)
                var gt = 0.0
                while gt <= timeline.duration + 0.001 {
                    let gx = timeToX(gt)
                    var vl = Path()
                    vl.move(to: CGPoint(x: gx, y: 0))
                    vl.addLine(to: CGPoint(x: gx, y: sz.height))
                    ctx.stroke(vl, with: .color(ui.line.opacity(0.28)), lineWidth: 1)
                    gt += stepSec
                }

                // Sampled Bezier / Linear / Hold curve
                if !track.keyframes.isEmpty {
                    let sampleCount = max(80, Int(sz.width / 3))
                    var curve = Path()
                    var fill = Path()
                    for i in 0...sampleCount {
                        let frac = Double(i) / Double(sampleCount)
                        let sampleT = frac * timeline.duration
                        let x = timeToX(sampleT)
                        let val = track.evaluate(at: sampleT) ?? track.minValue
                        let y = valueToY(val)
                        let pt = CGPoint(x: x, y: y)
                        if i == 0 {
                            curve.move(to: pt)
                            fill.move(to: CGPoint(x: x, y: sz.height - padY))
                            fill.addLine(to: pt)
                        } else {
                            curve.addLine(to: pt)
                            fill.addLine(to: pt)
                        }
                    }
                    fill.addLine(to: CGPoint(x: timeToX(timeline.duration), y: sz.height - padY))
                    fill.closeSubpath()
                    ctx.fill(fill, with: .color(color.opacity(track.muted ? 0.05 : 0.14)))
                    ctx.stroke(curve, with: .color(color.opacity(track.muted ? 0.35 : 0.95)), lineWidth: 1.8)
                }

                // Tangent lines for selected Bezier keyframe
                if case .keyframe(let selTrackID, let selKeyID) = selection,
                   selTrackID == track.id,
                   let kf = track.keyframes.first(where: { $0.id == selKeyID }),
                   kf.interpolation == .bezier {
                    let kp = CGPoint(x: timeToX(kf.time), y: valueToY(kf.value))
                    let inP = CGPoint(x: timeToX(kf.time + kf.inHandle.dt), y: valueToY(kf.value + kf.inHandle.dv))
                    let outP = CGPoint(x: timeToX(kf.time + kf.outHandle.dt), y: valueToY(kf.value + kf.outHandle.dv))
                    var lines = Path()
                    lines.move(to: inP)
                    lines.addLine(to: kp)
                    lines.addLine(to: outP)
                    ctx.stroke(lines, with: .color(ui.text.opacity(0.65)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 2)
                    .onEnded { tap in
                        let t = xToTime(tap.location.x)
                        let v = yToValue(tap.location.y)
                        let key = TimelineKeyframe(time: t, value: v, interpolation: .bezier)
                        mutateTrack(track.id) { $0.upsertKeyframe(key) }
                        let ref = KeyframeRef(trackID: track.id, keyframeID: key.id)
                        selectedKeyframes = [ref]
                        selection = .keyframe(trackID: track.id, keyframeID: key.id)
                    }
            )
            .onTapGesture {
                if !NSEvent.modifierFlags.contains(.command) {
                    selection = nil
                    selectedKeyframes.removeAll()
                }
            }

            // Bezier handle knobs for selected keyframe
            if case .keyframe(let selTrackID, let selKeyID) = selection,
               selTrackID == track.id,
               let kf = track.keyframes.first(where: { $0.id == selKeyID }),
               kf.interpolation == .bezier {
                let inPt = CGPoint(x: timeToX(kf.time + kf.inHandle.dt), y: valueToY(kf.value + kf.inHandle.dv))
                let outPt = CGPoint(x: timeToX(kf.time + kf.outHandle.dt), y: valueToY(kf.value + kf.outHandle.dv))

                bezierHandleKnob(at: inPt, color: ui.text) { dx, dy in
                    if dragStartHandle?.id != kf.id || dragStartHandle?.isOut != false {
                        dragStartHandle = (kf.id, false, kf.inHandle)
                    }
                    let startH = dragStartHandle?.handle ?? kf.inHandle
                    let dt = min(0, startH.dt + Double(dx / pixelsPerSecond))
                    let dv = startH.dv - Double(dy / usableH) * spanV
                    mutateKeyframe(trackID: track.id, keyID: kf.id) { k in
                        k.inHandle = BezierHandle(dt: dt, dv: dv)
                    }
                } onEnd: { dragStartHandle = nil }

                bezierHandleKnob(at: outPt, color: ui.accent) { dx, dy in
                    if dragStartHandle?.id != kf.id || dragStartHandle?.isOut != true {
                        dragStartHandle = (kf.id, true, kf.outHandle)
                    }
                    let startH = dragStartHandle?.handle ?? kf.outHandle
                    let dt = max(0, startH.dt + Double(dx / pixelsPerSecond))
                    let dv = startH.dv - Double(dy / usableH) * spanV
                    mutateKeyframe(trackID: track.id, keyID: kf.id) { k in
                        k.outHandle = BezierHandle(dt: dt, dv: dv)
                    }
                } onEnd: { dragStartHandle = nil }
            }

            // Keyframe diamonds
            ForEach(track.keyframes) { kf in
                let ref = KeyframeRef(trackID: track.id, keyframeID: kf.id)
                let isSelected = selectedKeyframes.contains(ref) || (selection == .keyframe(trackID: track.id, keyframeID: kf.id))
                let isMultiSelected = selectedKeyframes.count > 1 && selectedKeyframes.contains(ref)
                let kx = timeToX(kf.time)
                let ky = valueToY(kf.value)
                Rectangle()
                    .fill(isMultiSelected ? ui.statusWarning : (isSelected ? ui.accent : Color.white))
                    .overlay(Rectangle().stroke(Color.black.opacity(0.75), lineWidth: 1))
                    .frame(width: isSelected ? 9 : 7, height: isSelected ? 9 : 7)
                    .rotationEffect(.degrees(45))
                    .position(x: kx, y: ky)
                    .onTapGesture {
                        if NSEvent.modifierFlags.contains(.command) {
                            if selectedKeyframes.contains(ref) {
                                selectedKeyframes.remove(ref)
                            } else {
                                selectedKeyframes.insert(ref)
                            }
                            syncSingleSelectionFromSet()
                        } else {
                            selectedKeyframes = [ref]
                            selection = .keyframe(trackID: track.id, keyframeID: kf.id)
                        }
                    }
                    .contextMenu {
                        if selectedKeyframes.count > 1 && selectedKeyframes.contains(ref) {
                            multiKeyframeContextMenuItems
                        } else {
                            singleKeyframeContextMenuItems(track: track, kf: kf)
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { val in
                                // Let Cmd+drag initiate marquee multi-select instead of dragging a key
                                if NSEvent.modifierFlags.contains(.command) { return }
                                if selectedKeyframes.count > 1 && selectedKeyframes.contains(ref) {
                                    if dragStartMultiKeyframes.isEmpty {
                                        var snap: [KeyframeRef: (Double, Double)] = [:]
                                        for r in selectedKeyframes {
                                            if let tr = timeline.tracks.first(where: { $0.id == r.trackID }),
                                               let k = tr.keyframes.first(where: { $0.id == r.keyframeID }) {
                                                snap[r] = (k.time, k.value)
                                            }
                                        }
                                        dragStartMultiKeyframes = snap
                                    }
                                    let dt = Double(val.translation.width / pixelsPerSecond)
                                    let dvNorm = -Double(val.translation.height / usableH)
                                    let snapshot = dragStartMultiKeyframes
                                    mutateTimeline { st in
                                        for (r, base) in snapshot {
                                            guard let tIdx = st.tracks.firstIndex(where: { $0.id == r.trackID }),
                                                  let kIdx = st.tracks[tIdx].keyframes.firstIndex(where: { $0.id == r.keyframeID }) else { continue }
                                            let trSpan = max(1e-6, st.tracks[tIdx].maxValue - st.tracks[tIdx].minValue)
                                            st.tracks[tIdx].keyframes[kIdx].time = min(max(0, base.time + dt), st.duration)
                                            st.tracks[tIdx].keyframes[kIdx].value = min(max(st.tracks[tIdx].minValue, base.value + dvNorm * trSpan), st.tracks[tIdx].maxValue)
                                        }
                                        for idx in st.tracks.indices {
                                            st.tracks[idx].keyframes.sort { $0.time < $1.time }
                                        }
                                    }
                                } else {
                                    if dragStartKeyframe?.id != kf.id {
                                        dragStartKeyframe = (kf.id, kf.time, kf.value)
                                        selectedKeyframes = [ref]
                                        selection = .keyframe(trackID: track.id, keyframeID: kf.id)
                                    }
                                    let start = dragStartKeyframe ?? (kf.id, kf.time, kf.value)
                                    let nextT = min(max(0, start.time + Double(val.translation.width / pixelsPerSecond)), timeline.duration)
                                    let nextV = min(max(track.minValue, start.value - Double(val.translation.height / usableH) * spanV), track.maxValue)
                                    mutateKeyframe(trackID: track.id, keyID: kf.id) { k in
                                        k.time = nextT
                                        k.value = nextV
                                    }
                                }
                            }
                            .onEnded { _ in
                                dragStartKeyframe = nil
                                dragStartMultiKeyframes.removeAll()
                            }
                    )
            }
        }
        .frame(width: width, height: laneHeight)
    }

    private func bezierHandleKnob(
        at point: CGPoint,
        color: Color,
        onDrag: @escaping (CGFloat, CGFloat) -> Void,
        onEnd: @escaping () -> Void
    ) -> some View {
        Circle()
            .fill(color)
            .overlay(Circle().stroke(Color.black, lineWidth: 1))
            .frame(width: 8, height: 8)
            .position(point)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in onDrag(val.translation.width, val.translation.height) }
                    .onEnded { _ in onEnd() }
            )
    }

    // MARK: - Right-Click Context Menus & Multi-Selection Helpers

    @ViewBuilder
    private func singleKeyframeContextMenuItems(track: TimelineTrack, kf: TimelineKeyframe) -> some View {
        ForEach(KeyframeInterpolation.allCases, id: \.self) { mode in
            Button {
                let ref = KeyframeRef(trackID: track.id, keyframeID: kf.id)
                selectedKeyframes = [ref]
                selection = .keyframe(trackID: track.id, keyframeID: kf.id)
                mutateKeyframe(trackID: track.id, keyID: kf.id) { $0.interpolation = mode }
            } label: {
                if kf.interpolation == mode {
                    Label(mode.label, systemImage: "checkmark")
                } else {
                    Text(mode.label)
                }
            }
        }
        if kf.interpolation == .bezier {
            Divider()
            Button("Reset Bezier Handles") {
                mutateKeyframe(trackID: track.id, keyID: kf.id) {
                    $0.inHandle = BezierHandle(dt: -0.35, dv: 0)
                    $0.outHandle = BezierHandle(dt: 0.35, dv: 0)
                }
            }
        }
        Divider()
        Button(role: .destructive) {
            let ref = KeyframeRef(trackID: track.id, keyframeID: kf.id)
            selectedKeyframes.remove(ref)
            if selection == .keyframe(trackID: track.id, keyframeID: kf.id) { selection = nil }
            mutateTrack(track.id) { $0.removeKeyframe(id: kf.id) }
        } label: {
            Label("Delete Keyframe", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var multiKeyframeContextMenuItems: some View {
        Button {
            smoothSelectedKeyframes(epsilon: 0.03)
        } label: {
            Label("Smooth Interpolation (\(selectedKeyframes.count) Keys)", systemImage: "wand.and.stars")
        }
        Button("Smooth Light (Keep Detail)") {
            smoothSelectedKeyframes(epsilon: 0.015)
        }
        Button("Smooth Heavy (Fewest Keys)") {
            smoothSelectedKeyframes(epsilon: 0.065)
        }
        Divider()
        ForEach(KeyframeInterpolation.allCases, id: \.self) { mode in
            Button("Set All → \(mode.label)") {
                setSelectedKeyframesInterpolation(mode)
            }
        }
        Divider()
        Button(role: .destructive) {
            deleteSelectedKeyframes()
        } label: {
            Label("Delete \(selectedKeyframes.count) Keyframes", systemImage: "trash")
        }
    }

    private func updateSelection(forMarquee rect: CGRect) {
        let padY: CGFloat = 9
        let usableH = max(16, laneHeight - padY * 2)
        var picked: Set<KeyframeRef> = []
        for (idx, track) in timeline.tracks.enumerated() {
            let laneTop = CGFloat(idx) * (laneHeight + 1)
            let spanV = max(1e-6, track.maxValue - track.minValue)
            for kf in track.keyframes {
                let kx = timeToX(kf.time)
                let norm = min(max((kf.value - track.minValue) / spanV, 0), 1)
                let ky = laneTop + padY + usableH * CGFloat(1.0 - norm)
                if rect.contains(CGPoint(x: kx, y: ky)) {
                    picked.insert(KeyframeRef(trackID: track.id, keyframeID: kf.id))
                }
            }
        }
        selectedKeyframes = picked
        syncSingleSelectionFromSet()
    }

    private func syncSingleSelectionFromSet() {
        if selectedKeyframes.count == 1, let only = selectedKeyframes.first {
            selection = .keyframe(trackID: only.trackID, keyframeID: only.keyframeID)
        } else {
            selection = nil
        }
    }

    private func smoothSelectedKeyframes(epsilon: Double) {
        let grouped = Dictionary(grouping: selectedKeyframes, by: \.trackID)
        var keptRefs: Set<KeyframeRef> = []
        mutateTimeline { st in
            for (trackID, refs) in grouped {
                guard let idx = st.tracks.firstIndex(where: { $0.id == trackID }) else { continue }
                let idSet = Set(refs.map(\.keyframeID))
                st.tracks[idx].simplifyAndFitBezier(onlyIDs: idSet, epsilonNormalized: epsilon)
                for kf in st.tracks[idx].keyframes where idSet.contains(kf.id) {
                    keptRefs.insert(KeyframeRef(trackID: trackID, keyframeID: kf.id))
                }
            }
        }
        selectedKeyframes = keptRefs
        syncSingleSelectionFromSet()
    }

    private func setSelectedKeyframesInterpolation(_ mode: KeyframeInterpolation) {
        let targets = selectedKeyframes
        mutateTimeline { st in
            for idx in st.tracks.indices {
                let tid = st.tracks[idx].id
                for kIdx in st.tracks[idx].keyframes.indices {
                    let ref = KeyframeRef(trackID: tid, keyframeID: st.tracks[idx].keyframes[kIdx].id)
                    if targets.contains(ref) {
                        st.tracks[idx].keyframes[kIdx].interpolation = mode
                    }
                }
            }
        }
    }

    private func deleteSelectedKeyframes() {
        let targets = selectedKeyframes
        selectedKeyframes.removeAll()
        selection = nil
        mutateTimeline { st in
            for idx in st.tracks.indices {
                let tid = st.tracks[idx].id
                st.tracks[idx].keyframes.removeAll { targets.contains(KeyframeRef(trackID: tid, keyframeID: $0.id)) }
            }
        }
    }

    // MARK: - Right Inspector (Selected Keyframe, Multi-Keyframes, or Trigger Gate)

    @ViewBuilder
    private var inspectorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if selectedKeyframes.count > 1 {
                    multiKeyframeInspector
                } else {
                    switch selection {
                    case .keyframe(let trackID, let keyID):
                        if let track = timeline.tracks.first(where: { $0.id == trackID }),
                           let kf = track.keyframes.first(where: { $0.id == keyID }) {
                            keyframeInspector(track: track, kf: kf)
                        }
                    case .trigger(let trigID):
                        if let trig = timeline.triggers.first(where: { $0.id == trigID }) {
                            triggerInspector(trig)
                        }
                    case nil:
                        EmptyView()
                    }
                }
            }
            .padding(10)
        }
        .background(ui.panel)
    }

    private var multiKeyframeInspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(selectedKeyframes.count) KEYFRAMES")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ui.statusWarning)
                Spacer()
                Button {
                    selectedKeyframes.removeAll()
                    selection = nil
                } label: {
                    Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
            }

            Text("Right-click selected keys or use the controls below to smooth dense recordings into clean Bezier curves.")
                .font(.system(size: 9.5))
                .foregroundStyle(ui.dim)

            Button {
                smoothSelectedKeyframes(epsilon: 0.03)
            } label: {
                Label("Smooth Interpolation", systemImage: "wand.and.stars")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            HStack(spacing: 6) {
                Button("Light") { smoothSelectedKeyframes(epsilon: 0.015) }
                    .font(.system(size: 10))
                    .buttonStyle(.bordered)
                Button("Heavy") { smoothSelectedKeyframes(epsilon: 0.065) }
                    .font(.system(size: 10))
                    .buttonStyle(.bordered)
            }

            Divider()

            Text("Set Curve Type").font(.system(size: 10)).foregroundStyle(ui.dim)
            HStack(spacing: 4) {
                ForEach(KeyframeInterpolation.allCases, id: \.self) { mode in
                    Button(mode.label) {
                        setSelectedKeyframesInterpolation(mode)
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ui.raised, in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(ui.text)
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Button(role: .destructive) {
                deleteSelectedKeyframes()
            } label: {
                Label("Delete \(selectedKeyframes.count) Keyframes", systemImage: "trash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.bordered)
        }
    }

    private func keyframeInspector(track: TimelineTrack, kf: TimelineKeyframe) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("KEYFRAME")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ui.accent)
                Spacer()
                Button { selection = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
            }

            Text(track.address)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(ui.dim)

            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: "Time: %.2fs", kf.time)).font(.system(size: 10)).foregroundStyle(ui.text)
                Slider(
                    value: Binding(
                        get: { kf.time },
                        set: { next in mutateKeyframe(trackID: track.id, keyID: kf.id) { $0.time = next } }
                    ),
                    in: 0...max(0.1, timeline.duration)
                )
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: "Value: %.3f", kf.value)).font(.system(size: 10)).foregroundStyle(ui.text)
                Slider(
                    value: Binding(
                        get: { kf.value },
                        set: { next in mutateKeyframe(trackID: track.id, keyID: kf.id) { $0.value = next } }
                    ),
                    in: track.minValue...track.maxValue
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Curve").font(.system(size: 10)).foregroundStyle(ui.dim)
                Picker("", selection: Binding(
                    get: { kf.interpolation },
                    set: { next in mutateKeyframe(trackID: track.id, keyID: kf.id) { $0.interpolation = next } }
                )) {
                    ForEach(KeyframeInterpolation.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if kf.interpolation == .bezier {
                Button("Reset Bezier Handles") {
                    mutateKeyframe(trackID: track.id, keyID: kf.id) {
                        $0.inHandle = BezierHandle(dt: -0.35, dv: 0)
                        $0.outHandle = BezierHandle(dt: 0.35, dv: 0)
                    }
                }
                .font(.system(size: 10))
                .buttonStyle(.bordered)
            }

            Divider()

            Button(role: .destructive) {
                selection = nil
                mutateTrack(track.id) { $0.removeKeyframe(id: kf.id) }
            } label: {
                Label("Delete Keyframe", systemImage: "trash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.bordered)
        }
    }

    private func triggerInspector(_ trig: TimelineTriggerMarker) -> some View {
        let isWaiting = (timeline.waitingTriggerID == trig.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("BUS TRIGGER GATE")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ui.statusWarning)
                Spacer()
                Button { selection = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
            }

            TextField("Name", text: Binding(
                get: { trig.name },
                set: { next in mutateTrigger(trig.id) { $0.name = next } }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11))

            Toggle("Enabled", isOn: Binding(
                get: { trig.enabled },
                set: { next in mutateTrigger(trig.id) { $0.enabled = next } }
            ))
            .font(.system(size: 10.5))

            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: "Gate Time: %.2fs", trig.time)).font(.system(size: 10)).foregroundStyle(ui.text)
                Slider(
                    value: Binding(
                        get: { trig.time },
                        set: { next in mutateTrigger(trig.id) { $0.time = next } }
                    ),
                    in: 0...max(0.1, timeline.duration)
                )
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Bus Address").font(.system(size: 10)).foregroundStyle(ui.dim)
                    Spacer()
                    if !model.busSources.isEmpty {
                        Menu("Pick") {
                            ForEach(model.busSources.prefix(30), id: \.address) { src in
                                Button(src.label) {
                                    mutateTrigger(trig.id) { $0.condition.address = src.address }
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .font(.system(size: 9.5))
                    }
                }
                TextField("/audio/rms or /midi/cc/1", text: Binding(
                    get: { trig.condition.address },
                    set: { next in mutateTrigger(trig.id) { $0.condition.address = next } }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
            }

            HStack(spacing: 6) {
                Picker("Op", selection: Binding(
                    get: { trig.condition.op },
                    set: { next in mutateTrigger(trig.id) { $0.condition.op = next } }
                )) {
                    ForEach(CueFollowOp.allCases, id: \.self) { op in
                        Text(op.label).tag(op)
                    }
                }
                .labelsHidden()
                .frame(width: 90)

                Text(String(format: "%.2f", trig.condition.threshold))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.text)
            }

            Slider(
                value: Binding(
                    get: { trig.condition.threshold },
                    set: { next in mutateTrigger(trig.id) { $0.condition.threshold = next } }
                ),
                in: 0...1
            )

            Picker("Action", selection: Binding(
                get: {
                    if case .jumpTo = trig.action { return 1 }
                    return 0
                },
                set: { idx in
                    mutateTrigger(trig.id) {
                        $0.action = (idx == 0) ? .waitUntilMet : .jumpTo(0.0)
                    }
                }
            )) {
                Text("Wait for Bus").tag(0)
                Text("Jump to Time").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if case .jumpTo(let dest) = trig.action {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(format: "Jump Target: %.2fs", dest)).font(.system(size: 10)).foregroundStyle(ui.text)
                    Slider(
                        value: Binding(
                            get: { dest },
                            set: { next in mutateTrigger(trig.id) { $0.action = .jumpTo(next) } }
                        ),
                        in: 0...max(0.1, timeline.duration)
                    )
                }
            }

            if isWaiting {
                Button("Continue Now (Release Wait)") {
                    model.onTimelineReleaseWait?()
                }
                .buttonStyle(.borderedProminent)
                .font(.system(size: 10.5))
            }

            Divider()

            Button(role: .destructive) {
                selection = nil
                mutateTimeline { $0.removeTrigger(id: trig.id) }
            } label: {
                Label("Delete Trigger Gate", systemImage: "trash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Custom Track Popover

    private var customTrackPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add Bus Automation Track")
                .font(.system(size: 11.5, weight: .semibold))
            TextField("Bus Address (e.g. /node/s1/scale or /macro/a)", text: $customTrackAddress)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            TextField("Display Name (optional)", text: $customTrackName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            HStack {
                Text("Min:").font(.system(size: 10))
                TextField("0", value: $customTrackMin, format: .number).textFieldStyle(.roundedBorder).frame(width: 64)
                Text("Max:").font(.system(size: 10))
                TextField("1", value: $customTrackMax, format: .number).textFieldStyle(.roundedBorder).frame(width: 64)
            }
            HStack {
                Spacer()
                Button("Cancel") { showCustomTrackSheet = false }
                Button("Add Track") {
                    let addr = customTrackAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !addr.isEmpty {
                        model.onTimelineAddTrack?(addr, customTrackName.isEmpty ? nil : customTrackName, customTrackMin, customTrackMax)
                    }
                    showCustomTrackSheet = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .frame(width: 290)
    }

    // MARK: - Helpers

    private func timeToX(_ seconds: Double) -> CGFloat {
        12 + CGFloat(max(0, seconds)) * pixelsPerSecond
    }

    private func xToTime(_ x: CGFloat) -> Double {
        min(max(0, Double((x - 12) / pixelsPerSecond)), timeline.duration)
    }

    private func mutateTimeline(_ body: (inout TimelineState) -> Void) {
        var next = model.timeline
        body(&next)
        model.timeline = next
        model.onTimelineUpdate?(next)
    }

    private func mutateTrack(_ id: UUID, _ body: (inout TimelineTrack) -> Void) {
        mutateTimeline { st in
            if let idx = st.tracks.firstIndex(where: { $0.id == id }) {
                body(&st.tracks[idx])
            }
        }
    }

    private func mutateKeyframe(trackID: UUID, keyID: UUID, _ body: (inout TimelineKeyframe) -> Void) {
        mutateTrack(trackID) { tr in
            if let idx = tr.keyframes.firstIndex(where: { $0.id == keyID }) {
                body(&tr.keyframes[idx])
                tr.keyframes.sort { $0.time < $1.time }
            }
        }
    }

    private func mutateTrigger(_ id: UUID, _ body: (inout TimelineTriggerMarker) -> Void) {
        mutateTimeline { st in
            if let idx = st.triggers.firstIndex(where: { $0.id == id }) {
                body(&st.triggers[idx])
                st.triggers.sort { $0.time < $1.time }
            }
        }
    }

    private func addKeyframeAtPlayhead(trackID: UUID) {
        guard let track = timeline.tracks.first(where: { $0.id == trackID }) else { return }
        let liveVal = model.onTimelineReadCurrentValue?(track.address)
            ?? track.evaluate(at: timeline.playhead)
            ?? (track.minValue + (track.maxValue - track.minValue) * 0.5)
        let clamped = min(max(liveVal, track.minValue), track.maxValue)
        let kf = TimelineKeyframe(time: timeline.playhead, value: clamped, interpolation: .bezier)
        mutateTrack(trackID) { $0.upsertKeyframe(kf) }
        selection = .keyframe(trackID: trackID, keyframeID: kf.id)
    }

    private func addTriggerAtPlayhead() {
        let defaultAddr = model.busSources.first?.address ?? "/macro/a"
        let gateTime = max(0.5, timeline.playhead > 0.1 ? timeline.playhead : min(4.0, timeline.duration * 0.25))
        let marker = TimelineTriggerMarker(
            name: "Wait \(timeline.triggers.count + 1)",
            time: gateTime,
            condition: CueFollowTrigger(address: defaultAddr, op: .crossUp, threshold: 0.5),
            action: .waitUntilMet
        )
        mutateTimeline { $0.addTrigger(marker) }
        selection = .trigger(marker.id)
    }

    private func formatDuration(_ seconds: Double) -> String {
        if abs(seconds - seconds.rounded()) < 0.05 {
            return "\(Int(seconds.rounded()))"
        }
        return String(format: "%.1f", seconds)
    }

    private func applyDuration(_ dur: Double) {
        let clamped = min(max(1.0, dur.isFinite ? dur : 32.0), 3600.0)
        durationText = formatDuration(clamped)
        mutateTimeline {
            $0.duration = clamped
            $0.playhead = min($0.playhead, clamped)
        }
    }

    private func commitDurationText() {
        let trimmed = durationText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(trimmed), parsed.isFinite {
            applyDuration(parsed)
        } else {
            durationText = formatDuration(timeline.duration)
        }
    }

    private func swiftUIColor(_ hex: String) -> Color {
        if let rgb = KramaCore.RGBColor(hex: hex) {
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }
        return ui.accent
    }
}
