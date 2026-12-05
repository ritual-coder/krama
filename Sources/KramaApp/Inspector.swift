import AppKit
import KramaCore
import KramaRender
import SwiftUI
import UniformTypeIdentifiers

/// What the inspector shows: the selected pane's settings and their current values. It is
/// filled from the same settings list as `krm get`, so the two always agree.
@MainActor @Observable
final class InspectorModel {
    var name = ""
    var kind = ""
    var specs: [ParamSpec] = []
    var values: [String: ParamValue] = [:]
    var status = ""
    /// The theme's UI colours (KRAMA_SPEC.md Phase 3b).
    var ui = UIColors(KramaConfig().terminal)
    /// Which sections are open, e.g. "local", "macros", and "global/Playback". Primary
    /// sections start open so settings appear without extra clicks, and stay as left while running.
    var open: Set<String> = ["inputs", "local", "macros", "global/Mix", "global/Surface", "global/Slice",
                             "global/Quad Warp", "global/Mesh Warp", "global/Slice Groups", "global/Edge Blend", "global/Bezier Mask",
                             "global/Clip", "global/Cue",
                             "global/Layer 1", "global/Layer 2", "global/Layer 3", "global/Layer 4",
                             "global/Playback", "global/Trim", "global/Sound", "global/Document",
                             "global/Capture", "global/Camera In", "global/Monitor", "global/Local AI", "global/Crop", "global/Resize", "global/Pan & Zoom",
                             "global/Key", "global/Output", "global/NDI",
                             "global/Ramp", "global/Stops",
                             "global/Shape", "global/Circle", "global/Rectangle", "global/Polygon",
                             "global/Ring", "global/Line", "global/Star", "global/Transform",
                             "global/Signal", "global/Spread", "global/Data", "global/Vision", "global/Pd",
                             "global/Light", "global/Spot", "global/Shadows", "global/Environment",
                             "global/PBR Base", "global/Emissive", "global/Physical", "global/Text 3D",
                             "global/Render", "global/Camera", "global/Spline Path", "global/Waypoints", "global/Lens", "global/Focus", "global/Post-FX", "passes"]
    private var knownLocalGroups: Set<String> = ["Shader"]
    /// A shader's image inputs and the pane wired into each ("" when none).
    struct Input: Equatable { var name: String; var source: String }
    var inputs: [Input] = []
    /// Live thumbnails of a multi-pass shader's named intermediate buffers (`PASSES`).
    struct PassPreview: Equatable { var name: String; var width: Int; var height: Int; var picture: NSImage? = nil }
    var passes: [PassPreview] = []
    /// The other panes, which can be wired into an input.
    var sources: [String] = []
    @ObservationIgnored var onSet: ((String, ParamValue) -> Void)?
    @ObservationIgnored var onResetParam: ((String) -> Void)?
    /// Wire a pane into an input (nil empties it).
    @ObservationIgnored var onConnect: ((String, String?) -> Void)?
    /// A setting driven from a source by a patch (the parameter bus), as the inspector edits it.
    struct Drive: Equatable {
        var source: String
        var low: Double, high: Double
        var curve = 1.0, smooth = 0.1
        var invert = false
        var spring = 0.0
        var quantize = 0
        var hold = 0.0
    }
    /// Sources a setting can be driven from: a bus address and how it reads.
    struct Source: Equatable { var address: String; var label: String }
    /// The selected pane's driven settings, by setting name.
    var drives: [String: Drive] = [:]
    var driveSources: [Source] = []
    /// Recent normalized 0...1 samples per setting name for inline signal sparklines (Phase 7.3).
    var sparklines: [String: [Double]] = [:]
    /// Active virtual macros (`/macro/<name>`, 0...1).
    var macros: [String: Double] = [:]
    @ObservationIgnored var onMacro: ((String, Double) -> Void)?
    /// Drive a setting (nil stops it).
    @ObservationIgnored var onDrive: ((String, Drive?) -> Void)?
    /// The selected pane is a shader whose code can be opened in an editor pane.
    var canFork = false
    var canEditCode = false
    var editLabel = "Code"
    var canSendToOutput = false
    var isOnOutput = false
    @ObservationIgnored var onEditCode: (() -> Void)?
    @ObservationIgnored var onSendToOutput: (() -> Void)?
    /// Copy the selected shader to a new file and open it in a pane beside this one.
    @ObservationIgnored var onForkShader: (() -> Void)?
    /// The selected pane's setting waiting for a control to move (Learn), if any.
    var learning: String?
    /// Start (true) or stop (false) learning a setting.
    @ObservationIgnored var onLearn: ((String, Bool) -> Void)?
    /// Settings sent out as OSC, by setting name: the OSC address, like `/krama/angle`.
    var oscSends: [String: String] = [:]
    /// Send a setting out as OSC at an address ("" stops it).
    @ObservationIgnored var onOSCSend: ((String, String) -> Void)?
    /// The clock's tempo in beats a minute (`krm tempo`), shown when a setting follows the clock.
    var bpm = 120.0
    @ObservationIgnored var onTempo: ((Double) -> Void)?
    /// The selected pane's snapshots, newest first (`krm history`).
    struct Snapshot: Equatable { var number: Int; var time: String; var reason: String; var name: String?; var picture: NSImage? = nil }
    var history: [Snapshot] = []
    /// Put a snapshot's settings back.
    @ObservationIgnored var onRestore: ((Int) -> Void)?
    /// Take a snapshot of the selected pane now, with a name ("" for none).
    @ObservationIgnored var onSaveSnapshot: ((String) -> Void)?
    /// Delete a snapshot.
    @ObservationIgnored var onDeleteSnapshot: ((Int) -> Void)?
    /// Give a snapshot a new name ("" takes its name away).
    @ObservationIgnored var onRenameSnapshot: ((Int, String) -> Void)?
    /// (local section?, optional built-in group name, reset?): randomize or reset settings.
    @ObservationIgnored var onRandomizeOrReset: ((Bool, String?, Bool) -> Void)?
    @ObservationIgnored var onRename: ((String) -> Void)?
    /// Parameters of the selected pane pinned to the Control Surface / Presentation Mode.
    var pinnedParams: Set<String> = []
    /// Parameters of the selected pane exposed as live input sockets on its Patchbay node card.
    var exposedParams: Set<String> = []
    /// Parameters of the selected pane that have an automation track on the Timeline.
    var keyframedParams: Set<String> = []
    /// Parameters of the selected pane that have a keyframe right at the current Timeline playhead.
    var keyframedAtPlayhead: Set<String> = []
    /// Tracked parameters manually edited in the Inspector waiting for a keyframe click.
    var keyframedPending: Set<String> = []
    /// Per-pane Presentation Mode (Max/MSP style): show only pinned parameters.
    var presentationMode = false
    @ObservationIgnored var onTogglePin: ((String) -> Void)?
    @ObservationIgnored var onToggleExpose: ((String) -> Void)?
    @ObservationIgnored var onToggleKeyframe: ((String) -> Void)?
    @ObservationIgnored var onTogglePresentation: (() -> Void)?
    @ObservationIgnored var onOpenControlSurface: (() -> Void)?

    static let groupOrder = [
        "Mix", "Surface", "Slice", "Quad Warp", "Mesh Warp", "Slice Groups", "Edge Blend", "Bezier Mask",
        "Clip", "Cue",
        "Layer 1", "Layer 2", "Layer 3", "Layer 4", "Layer 5", "Layer 6", "Layer 7", "Layer 8",
        "Playback", "Trim", "Sound", "Document", "Capture", "Camera In", "Monitor", "Local AI", "Crop", "Resize", "Pan & Zoom",
        "Key", "Output", "NDI", "Shape", "Circle", "Rectangle", "Polygon", "Ring", "Line", "Star",
        "Transform", "Light", "Spot", "Shadows", "Environment", "PBR Base", "Emissive", "Physical",
        "Text 3D", "Render", "Camera", "Spline Path", "Waypoints", "Lens", "Focus", "Post-FX",
        "Ramp", "Stops", "Signal", "Spread", "Data", "Vision", "Pd", "Image", "Colour", "Sharing", "Settings"
    ]
    private var visibleSpecs: [ParamSpec] {
        presentationMode ? specs.filter { pinnedParams.contains($0.name) } : specs
    }
    /// Built-in settings (common and kind) grouped in a fixed order.
    var globalGroups: [(String, [ParamSpec])] { Self.grouped(visibleSpecs.filter { !$0.local }) }
    /// The node's own settings, from its file's header, in the order the file lists them.
    var localGroups: [(String, [ParamSpec])] { Self.grouped(visibleSpecs.filter(\.local)) }

    /// User-facing Inspector label for built-in parameter groups (`Playback` -> `Transport`, etc.).
    static func displayGroupName(_ group: String) -> String {
        switch group {
        case "Playback": "Transport"
        case "Sound": "Audio"
        case "Image": "Frame"
        case "Colour": "Color"
        case "Sharing": "Broadcast"
        default: group
        }
    }

    /// Groups in `groupOrder`; groups it does not know keep the order they first appear in.
    static func grouped(_ specs: [ParamSpec]) -> [(String, [ParamSpec])] {
        var names: [String] = []
        for spec in specs where !names.contains(spec.group) { names.append(spec.group) }
        return names.enumerated()
            .sorted { ((groupOrder.firstIndex(of: $0.element) ?? groupOrder.count), $0.offset) < ((groupOrder.firstIndex(of: $1.element) ?? groupOrder.count), $1.offset) }
            .map { name in (name.element, specs.filter { $0.group == name.element }) }
    }

    func ensureLocalGroupsOpen() {
        for (group, _) in localGroups where knownLocalGroups.insert(group).inserted {
            open.insert("local/" + group)
        }
    }
}

struct InspectorView: View {
    @Bindable var model: InspectorModel
    @State private var draftName = ""
    @State private var filterText = ""
    /// The snapshot whose name is being typed (0 for a new one); nil while no name box is shown.
    @State private var naming: Int?
    @State private var snapshotName = ""
    @FocusState private var nameBoxFocused: Bool
    private var ui: UIColors { model.ui }
    private var filterQuery: String { filterText.trimmingCharacters(in: .whitespaces).lowercased() }
    private func isOpen(_ key: String) -> Binding<Bool> {
        Binding(get: { model.open.contains(key) }, set: { if $0 { model.open.insert(key) } else { model.open.remove(key) } })
    }

    private func filteredGroups(_ groups: [(String, [ParamSpec])]) -> [(String, [ParamSpec])] {
        guard !filterQuery.isEmpty else { return groups }
        return groups.compactMap { group, specs in
            let matched = specs.filter {
                $0.label.lowercased().contains(filterQuery) || $0.name.lowercased().contains(filterQuery)
            }
            return matched.isEmpty ? nil : (group, matched)
        }
    }

    private func headerPill(_ title: String, systemImage: String, active: Bool = false, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CompactLabel(title: title, systemImage: systemImage, iconFont: .system(size: 9.5, weight: .medium))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(active ? tint : ui.dim)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(active ? tint.opacity(0.18) : ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(active ? tint.opacity(0.65) : ui.line, lineWidth: 1))
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var presentButton: some View {
        headerPill("Present", systemImage: model.presentationMode ? "pin.fill" : "pin", active: model.presentationMode, tint: ui.accent) {
            model.onTogglePresentation?()
        }
        .help(model.presentationMode ? "Presentation Mode is ON (showing pinned controls only). Click to show all parameters." : "Toggle per-pane Presentation Mode (show pinned Control Surface parameters only)")
    }

    private var outputButton: some View {
        headerPill(model.isOnOutput ? "On Air" : "Output", systemImage: "display", active: model.isOnOutput, tint: ui.catLiveIO) {
            model.onSendToOutput?()
        }
        .help(model.isOnOutput ? "Live on external Output window (click to focus Output)" : "Send this preview to the external Output window")
    }

    private var forkButton: some View {
        headerPill("Fork", systemImage: "doc.on.doc", tint: ui.dim) {
            model.onForkShader?()
        }
        .help("Clone this pane's file to a new copy and open it in a pane beside this one")
    }

    private func codeButton(tint: Color) -> some View {
        Button { model.onEditCode?() } label: {
            CompactLabel(
                title: model.editLabel,
                systemImage: model.canFork ? "chevron.left.forwardslash.chevron.right" : "pencil",
                iconFont: .system(size: 9.5, weight: .medium)
            )
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(tint.opacity(0.45), lineWidth: 1))
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.canFork
              ? "Open this shader's code in a pane beside it; Cmd+S saves and the shader reloads"
              : "Open this file in a pane beside it to edit; Cmd+S saves")
    }

    /// Node-defined parameters; skips nested sub-group headers when there is only one group.
    @ViewBuilder private func parametersSection(groups: [(String, [ParamSpec])], bandColor: Color, barColor: Color, controlTint: Color) -> some View {
        SectionHeader(title: "Parameters", open: isOpen("local"), bandColor: bandColor, barColor: barColor) {
            IconButton(systemName: "shuffle", help: "Randomize every parameter here") { model.onRandomizeOrReset?(true, nil, false) }
            IconButton(systemName: "arrow.counterclockwise", help: "Reset every parameter here to its default") { model.onRandomizeOrReset?(true, nil, true) }
        }
        if !filterQuery.isEmpty || model.open.contains("local") {
            if groups.count == 1, let only = groups.first {
                ForEach(only.1, id: \.name) { spec in
                    SettingRow(spec: spec, model: model, tint: controlTint)
                }
            } else {
                ForEach(groups, id: \.0) { group, specs in
                    SectionHeader(title: group, open: isOpen("local/" + group), indent: 12)
                    if !filterQuery.isEmpty || model.open.contains("local/" + group) {
                        ForEach(specs, id: \.name) { spec in
                            SettingRow(spec: spec, model: model, tint: controlTint).padding(.leading, 12)
                        }
                    }
                }
            }
        }
    }

    /// Top-level built-in section (Transport, Audio, Frame, Color, Broadcast, etc.).
    @ViewBuilder private func flatGroupSection(group: String, specs: [ParamSpec], bandColor: Color, barColor: Color, controlTint: Color) -> some View {
        let key = "global/" + group
        let title = InspectorModel.displayGroupName(group)
        SectionHeader(title: title, open: isOpen(key), bandColor: bandColor, barColor: barColor) {
            IconButton(systemName: "shuffle", help: "Randomize \(title) settings") { model.onRandomizeOrReset?(false, group, false) }
            IconButton(systemName: "arrow.counterclockwise", help: "Reset \(title) settings to defaults") { model.onRandomizeOrReset?(false, group, true) }
        }
        if !filterQuery.isEmpty || model.open.contains(key) {
            let hasInlinePathAuto = specs.contains(where: { $0.name == "path_progress" })
            ForEach(specs.filter { !(hasInlinePathAuto && $0.name == "path_auto") }, id: \.name) { spec in
                SettingRow(spec: spec, model: model, tint: controlTint)
            }
            if group == "Output" {
                let isOpenWindow = model.values["enabled"] == .bool(true)
                HStack {
                    Button {
                        model.onSet?("enabled", .bool(true))
                    } label: {
                        CompactLabel(title: isOpenWindow ? "Focus Output Window" : "Open Output Window",
                                     systemImage: isOpenWindow ? "macwindow" : "macwindow.badge.plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isOpenWindow ? ui.text : ui.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background((isOpenWindow ? ui.control : ui.accent.opacity(0.14)), in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(isOpenWindow ? ui.line : ui.accent.opacity(0.5), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Re-open or bring the external Output window to front")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
    }

    /// Snapshots of this pane's settings; clicking one puts its settings back.
    @ViewBuilder private var historyList: some View {
        SectionHeader(title: "Snapshots", open: isOpen("history"), bandColor: ui.bandHistory, barColor: ui.secondaryAccent)
        if model.open.contains("history") {
            VStack(alignment: .leading, spacing: 6) {
                if naming == 0 {
                    nameBox
                } else {
                    Button { startNaming(0, "") } label: {
                        CompactLabel(title: "Save snapshot", systemImage: "camera")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ui.secondaryAccent)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Keep these settings, with a name, to come back to them later")
                }
                if model.history.isEmpty {
                    Text("No snapshots yet. Save snapshot keeps these settings to come back to.")
                        .font(.caption).foregroundStyle(ui.dim)
                }
                ForEach(model.history, id: \.number) { snapshot in
                    if naming == snapshot.number { nameBox } else {
                        HStack(spacing: 6) {
                            Button { model.onRestore?(snapshot.number) } label: {
                                HStack {
                                    if let picture = snapshot.picture {  // the pane as it looked then
                                        Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                                            .frame(width: 48, height: 30).clipped()
                                            .overlay(Rectangle().stroke(ui.line, lineWidth: 1))
                                    }
                                    Text("\(snapshot.number)").monospacedDigit().foregroundStyle(ui.faint)
                                    Text(snapshot.reason).foregroundStyle(ui.text)
                                    Spacer()
                                    Text(snapshot.time).monospacedDigit().foregroundStyle(ui.dim)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Put these settings back")
                            IconButton(systemName: "pencil", help: "Rename this snapshot") { startNaming(snapshot.number, snapshot.name ?? "") }
                            IconButton(systemName: "trash", help: "Delete this snapshot") { model.onDeleteSnapshot?(snapshot.number) }
                        }
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                    }
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
    }

    private func startNaming(_ number: Int, _ name: String) {
        snapshotName = name
        naming = number
        DispatchQueue.main.async { nameBoxFocused = true }  // the box takes the typing at once, not the terminal
    }

    /// In place, not a dialog: type a name, Enter (or Save) keeps it, Cancel drops it.
    private var nameBox: some View {
        HStack {
            TextField("", text: $snapshotName, prompt: Text("Snapshot name").foregroundStyle(ui.faint))
                .labelsHidden()
                .textFieldStyle(LineFieldStyle())
                .focused($nameBoxFocused)
                .onSubmit(finishNaming)
            Button("Save", action: finishNaming).foregroundStyle(ui.accent)
            Button("Cancel") { naming = nil }.foregroundStyle(ui.dim)
        }
        .buttonStyle(.plain)
    }

    private func finishNaming() {
        let name = snapshotName.trimmingCharacters(in: .whitespaces)
        if naming == 0 { model.onSaveSnapshot?(name) } else if let number = naming { model.onRenameSnapshot?(number, name) }
        naming = nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.name.isEmpty {
                Text("Click a pane to see its settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(ui.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let catColor = ui.patchbayCategoryColor(forKind: model.kind)
                let primaryTint = ui.fullCategoryCoding ? catColor : ui.accent
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                TextField("Name", text: $draftName)
                                    .labelsHidden()
                                    .font(.system(size: 13, weight: .semibold))
                                    .textFieldStyle(LineFieldStyle())
                                    .onSubmit { if draftName != model.name { model.onRename?(draftName) } }
                                HStack(spacing: 4) {
                                    Circle().fill(catColor).frame(width: 6, height: 6)
                                    Text(model.kind.uppercased())
                                        .font(.system(size: 9, weight: .bold))
                                        .tracking(0.8)
                                        .foregroundStyle(ui.dim)
                                        .lineLimit(1)
                                }
                                .fixedSize()
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                            }
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 5) {
                                    presentButton
                                    if model.canSendToOutput { outputButton }
                                    if model.canFork { forkButton }
                                    if model.canEditCode { codeButton(tint: primaryTint) }
                                    Spacer(minLength: 0)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        presentButton
                                        if model.canSendToOutput { outputButton }
                                        Spacer(minLength: 0)
                                    }
                                    if model.canFork || model.canEditCode {
                                        HStack(spacing: 5) {
                                            if model.canFork { forkButton }
                                            if model.canEditCode { codeButton(tint: primaryTint) }
                                            Spacer(minLength: 0)
                                        }
                                    }
                                }
                            }
                            if !model.status.isEmpty {
                                Text(model.status).font(.caption).foregroundStyle(Color(.sRGB, red: 1, green: 0.42, blue: 0.42))
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 10)
                        .background(ui.raised)
                        .overlay(alignment: .leading) { Rectangle().fill(primaryTint).frame(width: 3) }
                        Rectangle().fill(ui.line).frame(height: 1)
                        if model.presentationMode {
                            HStack(spacing: 6) {
                                Image(systemName: "pin.fill").font(.system(size: 9.5)).foregroundStyle(ui.accent)
                                    .help("Presentation Mode active (showing pinned controls only)")
                                Text("PRESENTATION · \(model.pinnedParams.count) PINNED")
                                    .font(.system(size: 9, weight: .bold))
                                    .tracking(0.6)
                                    .foregroundStyle(ui.accent)
                                Spacer()
                                Button { model.onOpenControlSurface?() } label: {
                                    Text("Surface")
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(ui.text)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 3))
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help("Open Control Surface")
                                Button { model.onTogglePresentation?() } label: {
                                    Text("All")
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(ui.dim)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help("Exit Presentation Mode")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(ui.accent.opacity(0.08))
                            Rectangle().fill(ui.line).frame(height: 1)
                            if model.pinnedParams.isEmpty {
                                Text("No parameters pinned to this pane's Presentation Mode yet. Exit to pin parameters with the pin icon.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(ui.dim)
                                    .padding(.horizontal, 10).padding(.vertical, 10)
                            }
                        }
                        if model.specs.count > 6 && !model.presentationMode {
                            HStack(spacing: 6) {
                                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 10)).foregroundStyle(ui.faint)
                                    .help("Filter parameters by name")
                                TextField("", text: $filterText, prompt: Text("Filter parameters…").foregroundStyle(ui.faint))
                                    .labelsHidden()
                                    .font(.system(size: 11))
                                    .textFieldStyle(.plain)
                                if !filterText.isEmpty {
                                    IconButton(systemName: "xmark", help: "Clear filter") { filterText = "" }
                                }
                            }
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            Rectangle().fill(ui.line).frame(height: 1)
                        }
                        if !model.inputs.isEmpty, filterQuery.isEmpty {
                            SectionHeader(title: "Inputs", open: isOpen("inputs"), bandColor: ui.bandInputs, barColor: ui.catLiveIO)
                            if model.open.contains("inputs") {
                                ForEach(model.inputs, id: \.name) { input in SourceChooser(input: input, model: model) }
                            }
                        }
                        let global = filteredGroups(model.globalGroups)
                        let local = filteredGroups(model.localGroups)
                        let globalTint = ui.accent
                        let localTint = ui.fullCategoryCoding ? catColor : ui.secondaryAccent
                        if !local.isEmpty {
                            parametersSection(groups: local, bandColor: ui.bandShader, barColor: localTint, controlTint: localTint)
                        }
                        if !model.macros.isEmpty, filterQuery.isEmpty {
                            SectionHeader(title: "Macros", open: isOpen("macros"), bandColor: ui.bandInputs, barColor: ui.secondaryAccent)
                            if model.open.contains("macros") {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(model.macros.keys.sorted(), id: \.self) { macroName in
                                        let current = model.macros[macroName] ?? 0
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack {
                                                Text(macroName).foregroundStyle(ui.text)
                                                Spacer()
                                                NumberBox(value: current, range: 0...1, width: 56) { model.onMacro?(macroName, $0) }
                                            }
                                            ThinSlider(value: current, range: 0...1, tint: ui.secondaryAccent, onReset: { model.onMacro?(macroName, 0) }) { new, _ in
                                                model.onMacro?(macroName, new)
                                            }
                                        }
                                    }
                                }
                                .font(.system(size: 11))
                                .padding(.horizontal, 10).padding(.vertical, 8)
                            }
                        }
                        ForEach(global, id: \.0) { group, specs in
                            flatGroupSection(group: group, specs: specs, bandColor: ui.bandDrawing, barColor: globalTint, controlTint: globalTint)
                        }
                        if !model.passes.isEmpty, filterQuery.isEmpty {
                            SectionHeader(title: "Render Passes", open: isOpen("passes"), bandColor: ui.bandShader, barColor: primaryTint)
                            if model.open.contains("passes") {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(model.passes, id: \.name) { pass in
                                        HStack(spacing: 8) {
                                            if let picture = pass.picture {
                                                Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                                                    .frame(width: 72, height: 42).clipped()
                                                    .overlay(Rectangle().stroke(ui.line, lineWidth: 1))
                                            } else {
                                                Rectangle().fill(ui.chassis)
                                                    .frame(width: 72, height: 42)
                                                    .overlay(Rectangle().stroke(ui.line, lineWidth: 1))
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(pass.name).font(.system(size: 11, weight: .medium)).foregroundStyle(ui.text)
                                                Text("\(pass.width)×\(pass.height)").font(.system(size: 10).monospacedDigit()).foregroundStyle(ui.dim)
                                            }
                                            Spacer()
                                        }
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                            }
                        }
                        if filterQuery.isEmpty { historyList }
                    }
                }
            }
        }
        .foregroundStyle(ui.text)
        .background(ui.panel)
        .tint(ui.fullCategoryCoding ? ui.patchbayCategoryColor(forKind: model.kind) : ui.accent)
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
        .onAppear { draftName = model.name }
        .onChange(of: model.name) { draftName = model.name; filterText = "" }
    }
}

/// One setting as a row: its name on the left, its value on the right, and for numbers a thin
/// bar under them that works as a slider.
private struct SettingRow: View {
    let spec: ParamSpec
    @Bindable var model: InspectorModel
    var tint: Color? = nil
    /// A slider's value while it is held, for settings sent only on release.
    @State private var dragging: Double?
    @Environment(\.ui) private var ui

    private var driveKey: String { "drive/" + spec.name }
    private var controlTint: Color { model.drives[spec.name] != nil ? ui.secondaryAccent : (tint ?? ui.accent) }

    /// The MOD tag beside a setting: lit while a source drives it or it is sent as OSC; opens the panel.
    private func driveButton(for name: String, help: String? = nil) -> some View {
        let key = "drive/" + name
        return ModTag(active: model.drives[name] != nil || model.oscSends[name] != nil) {
            if model.open.contains(key) { model.open.remove(key) } else { model.open.insert(key) }
        }
        .help(help ?? (model.drives[name] != nil ? "Driven by a source: click to change" : "Drive this setting from a source, or send it out as OSC"))
    }

    private var driveButton: some View { driveButton(for: spec.name) }

    private var isPinned: Bool { model.pinnedParams.contains(spec.name) }
    private var isExposed: Bool { model.exposedParams.contains(spec.name) }
    private var isKeyframed: Bool { model.keyframedParams.contains(spec.name) }
    private var isKeyframedHere: Bool { model.keyframedAtPlayhead.contains(spec.name) }
    private var isKeyframePending: Bool { model.keyframedPending.contains(spec.name) }

    /// Insert or update a Timeline keyframe for this parameter at the current playhead.
    private var keyframeButton: some View {
        Button { model.onToggleKeyframe?(spec.name) } label: {
            let iconName = isKeyframePending ? "diamond.inset.filled" : (isKeyframedHere ? "diamond.fill" : "diamond")
            let tintColor = isKeyframePending ? ui.accent : (isKeyframedHere ? ui.statusWarning : (isKeyframed ? ui.accent : ui.faint))
            Image(systemName: iconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(tintColor)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isKeyframePending
              ? "Value changed — click to record Timeline keyframe at current playhead"
              : (isKeyframedHere
                 ? "Keyframe at current playhead (move slider & click to update, or click again to remove)"
                 : "Add Timeline keyframe at current playhead for \(spec.label)"))
    }

    /// Pin / unpin this parameter descriptor to the Control Surface and this pane's Presentation Mode.
    private var pinButton: some View {
        Button { model.onTogglePin?(spec.name) } label: {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(isPinned ? ui.accent : ui.faint)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isPinned ? "Unpin from Control Surface" : "Pin to Control Surface & Presentation Mode")
    }

    /// Expose / hide this parameter as a live input port on the node in Patchbay (`[+]`).
    private var exposeButton: some View {
        Button { model.onToggleExpose?(spec.name) } label: {
            Image(systemName: isExposed ? "plus.square.fill" : "plus.square")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isExposed ? ui.secondaryAccent : ui.faint)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExposed ? "Remove exposed parameter port from Patchbay node" : "Expose parameter on Patchbay node")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            control
            if spec.kind != .color, spec.kind != .text, model.open.contains(driveKey) {
                DrivePanel(spec: spec, model: model, tint: controlTint)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 5)
        .tint(controlTint)
        .help(spec.summary)
    }

    private var label: some View {
        Text(spec.label)
            .foregroundStyle(ui.text)
            .lineLimit(1)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { model.onResetParam?(spec.name) }
    }

    @ViewBuilder private var modStatusStrip: some View {
        let trace = model.sparklines[spec.name]
        let hasTrace = (trace?.count ?? 0) >= 2
        if model.drives[spec.name] != nil || hasTrace {
            HStack(spacing: 6) {
                if let drive = model.drives[spec.name] {
                    DriveSourceBadge(source: drive.source)
                }
                Spacer(minLength: 4)
                if let trace, trace.count >= 2 {
                    InlineSparkline(samples: trace, tint: controlTint)
                }
            }
        }
    }

    @ViewBuilder private var control: some View {
        switch spec.kind {
        case .bool:
            let on = model.values[spec.name] == .bool(true)
            if spec.name == "run_now" {
                Button {
                    if !on { model.onSet?(spec.name, .bool(true)) }
                } label: {
                    HStack(spacing: 6) {
                        if on {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.72)
                                .frame(width: 12, height: 12)
                            Text("Running Model…")
                                .font(.system(size: 11, weight: .semibold))
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("Run Now")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .foregroundStyle(on ? ui.statusWarning : ui.chassis)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(on ? ui.statusWarning.opacity(0.18) : ui.accent)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(on ? ui.statusWarning.opacity(0.85) : ui.accent, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(on)
                .help(on ? "Local AI model is currently generating…" : spec.label)
            } else if spec.name == "apply_last" {
                Button {
                    model.onSet?(spec.name, .bool(true))
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("Apply Last Actions")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(ui.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(ui.raised))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(spec.label)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        label.layoutPriority(1)
                        Spacer(minLength: 4)
                        keyframeButton
                        pinButton
                        exposeButton
                        driveButton
                        CheckBox(isOn: on, tint: controlTint) { model.onSet?(spec.name, .bool(!on)) }.accessibilityLabel(spec.label)
                    }
                    modStatusStrip
                }
            }
        case .number(let range):
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    label.layoutPriority(1)
                    Spacer(minLength: 4)
                    keyframeButton
                    pinButton
                    exposeButton
                    driveButton
                    NumberBox(value: dragging ?? number, range: range, step: spec.step, unbounded: spec.unbounded) { model.onSet?(spec.name, .float($0)) }
                }
                modStatusStrip
                ThinSlider(value: dragging ?? number, range: range, step: spec.step, tint: controlTint, onReset: {
                    dragging = nil
                    model.onResetParam?(spec.name)
                }) { new, editing in
                    if spec.live { model.onSet?(spec.name, .float(new)); dragging = nil }
                    else if editing { dragging = new }
                    else { model.onSet?(spec.name, .float(new)); dragging = nil }  // released: send it once
                }
                .accessibilityLabel(spec.label)
                if spec.name == "path_progress", model.specs.contains(where: { $0.name == "path_auto" }) {
                    let autoOn = model.values["path_auto"] == .bool(true)
                    HStack(spacing: 6) {
                        CheckBox(isOn: autoOn, tint: controlTint) {
                            model.onSet?("path_auto", .bool(!autoOn))
                        }
                        .accessibilityLabel("Auto Path Progress")
                        Text("Auto")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(autoOn ? controlTint : ui.text)
                            .lineLimit(1)
                            .fixedSize()
                            .onTapGesture { model.onSet?("path_auto", .bool(!autoOn)) }
                        Text(autoOn ? "Moving along path" : "Manual hold")
                            .font(.system(size: 9.5))
                            .foregroundStyle(ui.dim)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                    .help("Auto-advance along spline path (uncheck to scrub and hold Path Progress manually)")
                }
            }
        case .choice(let options):
            let current: String = { if case .string(let s)? = model.values[spec.name] { return s }; return options.first ?? "" }()
            let useChooser = options.count > 4 || options.reduce(0, { $0 + $1.count }) > 28
            if useChooser {
                VStack(alignment: .leading, spacing: 4) {
                    InlineChooser(label: spec.label, options: options.map { ($0, $0) }, selected: current, tint: controlTint) {
                        model.onSet?(spec.name, .string($0))
                    }
                    HStack(spacing: 5) {
                        Spacer(minLength: 4)
                        keyframeButton
                        pinButton
                        exposeButton
                        driveButton
                    }
                    modStatusStrip
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) { label.layoutPriority(1); Spacer(minLength: 4); keyframeButton; pinButton; exposeButton; driveButton }
                    modStatusStrip
                    Segments(options: options, selected: current, tint: controlTint) { model.onSet?(spec.name, .string($0)) }
                }
            }
        case .color:
            let rgb: KramaCore.RGBColor = {
                if case .string(let hex)? = model.values[spec.name], let c = KramaCore.RGBColor(hex: hex) { return c }
                return KramaCore.RGBColor(r: 1, g: 1, b: 1, a: 1)
            }()
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    label.layoutPriority(1)
                    Text(rgb.hexRGBA)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(ui.dim)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 4)
                    pinButton
                    exposeButton
                    driveButton(for: spec.name, help: "Drive hue from a source (MOD), or send out as OSC")
                    ColorPicker("", selection: Binding(
                        get: { Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: rgb.a) },
                        set: { new in
                            guard let c = NSColor(new).usingColorSpace(.sRGB) else { return }
                            model.onSet?(spec.name, .string(KramaCore.RGBColor(
                                r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent
                            ).hex))
                        }), supportsOpacity: true)
                    .labelsHidden()
                }
                modStatusStrip
                if model.open.contains(driveKey) {
                    DrivePanel(spec: spec, model: model, tint: controlTint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    ColorChannelRow(baseSpec: spec, channel: "r", title: "R", value: rgb.r,
                                    channelTint: Color(.sRGB, red: 0.90, green: 0.30, blue: 0.30),
                                    model: model) { newR in
                        var next = rgb; next.r = newR
                        model.onSet?(spec.name, .string(next.hex))
                    }
                    ColorChannelRow(baseSpec: spec, channel: "g", title: "G", value: rgb.g,
                                    channelTint: Color(.sRGB, red: 0.24, green: 0.76, blue: 0.44),
                                    model: model) { newG in
                        var next = rgb; next.g = newG
                        model.onSet?(spec.name, .string(next.hex))
                    }
                    ColorChannelRow(baseSpec: spec, channel: "b", title: "B", value: rgb.b,
                                    channelTint: Color(.sRGB, red: 0.28, green: 0.56, blue: 0.94),
                                    model: model) { newB in
                        var next = rgb; next.b = newB
                        model.onSet?(spec.name, .string(next.hex))
                    }
                    ColorChannelRow(baseSpec: spec, channel: "a", title: "A", value: rgb.a,
                                    channelTint: Color(.sRGB, red: 0.78, green: 0.80, blue: 0.86),
                                    model: model) { newA in
                        var next = rgb; next.a = newA
                        model.onSet?(spec.name, .string(next.hex))
                    }
                }
                .padding(.leading, 8)
            }
        case .text:
            let currentText: String = { if case .string(let s)? = model.values[spec.name] { return s }; return "" }()
            if spec.name == "stops" {
                GradientStopsEditor(value: currentText, ui: ui) { updated in
                    model.onSet?(spec.name, .string(updated))
                }
            } else {
                TextSettingRow(spec: spec, nodeKind: model.kind, value: currentText, ui: ui) { updated in
                    model.onSet?(spec.name, .string(updated))
                }
            }
        }
    }

    private var number: Double {
        if case .float(let v)? = model.values[spec.name] { return v }
        return 0
    }
}

/// One RGB channel slider + value readout + independent MOD toggle under a `.color` setting.
private struct ColorChannelRow: View {
    let baseSpec: ParamSpec
    let channel: String
    let title: String
    let value: Double
    let channelTint: Color
    @Bindable var model: InspectorModel
    let apply: (Double) -> Void
    @Environment(\.ui) private var ui

    private var targetName: String { "\(baseSpec.name).\(channel)" }
    private var driveKey: String { "drive/" + targetName }
    private var isDriven: Bool { model.drives[targetName] != nil }
    private var activeTint: Color { isDriven ? ui.secondaryAccent : channelTint }
    private var channelSpec: ParamSpec {
        ParamSpec(targetName, .number(0...1), "\(baseSpec.label) \(title) channel (0–1)",
                  group: baseSpec.group)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(channelTint)
                    .frame(width: 11, alignment: .leading)
                Spacer(minLength: 4)
                Button { model.onToggleKeyframe?(targetName) } label: {
                    let pending = model.keyframedPending.contains(targetName)
                    let atHere = model.keyframedAtPlayhead.contains(targetName)
                    let tracked = model.keyframedParams.contains(targetName)
                    Image(systemName: pending ? "diamond.inset.filled" : (atHere ? "diamond.fill" : "diamond"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(pending ? ui.accent : (atHere ? ui.statusWarning : (tracked ? ui.accent : ui.faint)))
                        .frame(width: 15, height: 15)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add Timeline keyframe at current playhead for \(title) channel")
                Button { model.onToggleExpose?(targetName) } label: {
                    let exposed = model.exposedParams.contains(targetName)
                    Image(systemName: exposed ? "plus.square.fill" : "plus.square")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(exposed ? ui.secondaryAccent : ui.faint)
                        .frame(width: 15, height: 15)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.exposedParams.contains(targetName) ? "Remove \(title) channel port from Patchbay node" : "Expose \(title) channel on Patchbay node")
                ModTag(active: isDriven || model.oscSends[targetName] != nil) {
                    if model.open.contains(driveKey) { model.open.remove(driveKey) } else { model.open.insert(driveKey) }
                }
                .help(isDriven ? "Driven by a source: click to change" : "Modulate the \(title) channel from a source, or send out as OSC")
                NumberBox(value: value, range: 0...1, width: 46, apply: apply)
            }
            if model.drives[targetName] != nil || (model.sparklines[targetName]?.count ?? 0) >= 2 {
                HStack(spacing: 6) {
                    if let drive = model.drives[targetName] {
                        DriveSourceBadge(source: drive.source)
                    }
                    Spacer(minLength: 4)
                    if let trace = model.sparklines[targetName], trace.count >= 2 {
                        InlineSparkline(samples: trace, tint: activeTint)
                    }
                }
            }
            ThinSlider(value: value, range: 0...1, tint: activeTint) { new, _ in
                apply(new)
            }
            .accessibilityLabel("\(baseSpec.label) \(title)")
            if model.open.contains(driveKey) {
                DrivePanel(spec: channelSpec, model: model, tint: activeTint)
            }
        }
    }
}

/// Compact source tag shown beside a modulated setting (`← lfo.sine`, `← sig.lfo1`, ...).
private struct DriveSourceBadge: View {
    let source: String
    @Environment(\.ui) private var ui

    var body: some View {
        Text("← " + shortSource(source))
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(ui.secondaryAccent)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(ui.secondaryAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.secondaryAccent.opacity(0.45), lineWidth: 1))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func shortSource(_ address: String) -> String {
        let parts = address.split(separator: "/").map(String.init)
        if parts.count >= 2, parts[0] == "sig" {
            let port = parts.count >= 3 ? parts[2] : "out"
            return port == "out" ? parts[1] : "\(parts[1]).\(port)"
        }
        if parts.count >= 4, parts[0] == "vision", parts[1] == "track" { return "\(parts[2]).\(parts[3])" }
        if parts.count >= 2, parts[0] == "lfo" { return "lfo.\(parts[1])" }
        if parts.count >= 3, parts[0] == "audio", let band = parts.last { return "audio.\(band)" }
        if parts.count >= 3, parts[0] == "time", parts[1] == "clock" { return "clock.\(parts[2])" }
        if parts.count >= 2, parts[0] == "midi", let ctl = parts.last { return "midi.\(ctl)" }
        if parts.count >= 3, parts[0] == "gamepad", let ctl = parts.last { return "gamepad.\(ctl)" }
        if parts.count >= 2, parts[0] == "macro" { return "macro.\(parts[1])" }
        if parts.count >= 2, parts[0] == "osc", let ctl = parts.last { return "osc.\(ctl)" }
        if parts.count == 2 { return "\(parts[0]).\(parts[1])" }
        return parts.first ?? address
    }
}

/// Compact inline rolling oscilloscope trace next to driven parameters (`Phase 7.3`).
private struct InlineSparkline: View {
    let samples: [Double]
    let tint: Color
    @Environment(\.ui) private var ui

    var body: some View {
        Canvas { ctx, size in
            guard samples.count >= 2 else { return }
            var path = Path()
            for (i, s) in samples.enumerated() {
                let x = CGFloat(i) / CGFloat(samples.count - 1) * (size.width - 2) + 1
                let y = size.height - 1 - CGFloat(min(max(s, 0), 1)) * (size.height - 2)
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(path, with: .color(tint), lineWidth: 1.2)
        }
        .frame(width: 38, height: 14)
        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 2))
        .overlay(RoundedRectangle(cornerRadius: 2).stroke(ui.line, lineWidth: 0.5))
        .help("Live signal history")
    }
}

/// Which pane feeds an image input: a row showing the current source that opens its choices
/// just below, inside the inspector. Not a pop-up menu: macOS misplaces pop-up menus of a
/// full-screen window on a second display, and they close by themselves.
private struct SourceChooser: View {
    let input: InspectorModel.Input
    @Bindable var model: InspectorModel
    @Environment(\.ui) private var ui
    private var key: String { "input/" + input.name }
    private var expanded: Bool { model.open.contains(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if expanded { model.open.remove(key) } else { model.open.insert(key) }
            } label: {
                HStack {
                    Text(input.name).foregroundStyle(ui.text)
                    Spacer()
                    HStack(spacing: 6) {
                        Text(input.source.isEmpty ? "None" : input.source)
                            .foregroundStyle(input.source.isEmpty ? ui.dim : ui.catLiveIO)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                            .foregroundStyle(ui.dim)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                // A source that is gone still shows, so the current choice is always listed.
                let names = model.sources.contains(input.source) || input.source.isEmpty ? model.sources : model.sources + [input.source]
                VStack(alignment: .leading, spacing: 1) {
                    ForEach([""] + names, id: \.self) { name in
                        Button {
                            model.open.remove(key)
                            if name != input.source { model.onConnect?(input.name, name.isEmpty ? nil : name) }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).opacity(name == input.source ? 1 : 0)
                                Text(name.isEmpty ? "None" : name)
                                Spacer()
                            }
                            .foregroundStyle(name == input.source ? ui.catLiveIO : ui.text)
                            .padding(.vertical, 2).padding(.horizontal, 6)
                            .background(name == input.source ? ui.catLiveIO.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}

/// Under a setting: which source drives it, and how. Every change applies at once.
private struct DrivePanel: View {
    let spec: ParamSpec
    @Bindable var model: InspectorModel
    var tint: Color? = nil
    @State private var choosing = false
    /// The OSC address being typed; sent with Enter.
    @State private var oscAddress = ""
    @Environment(\.ui) private var ui

    private var activeTint: Color { tint ?? ui.secondaryAccent }
    private var drive: InspectorModel.Drive? { model.drives[spec.name] }
    private var fullRange: ClosedRange<Double> { if case .number(let r) = spec.kind { return r }; return 0...1 }
    private var hasRange: Bool {
        if case .number = spec.kind { return true }
        if case .color = spec.kind { return true }
        return false
    }

    private func send(_ change: (inout InspectorModel.Drive) -> Void) {
        guard var d = drive else { return }
        change(&d)
        model.onDrive?(spec.name, d)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { choosing.toggle() } label: {
                HStack {
                    Text("From").foregroundStyle(ui.dim)
                    Spacer()
                    Text(label(of: drive?.source)).foregroundStyle(ui.text)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(choosing ? 180 : 0)).foregroundStyle(ui.faint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if model.learning == spec.name {
                HStack {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(activeTint)
                    Text("Move a MIDI or gamepad control or change an OSC value…").foregroundStyle(ui.dim)
                    Spacer()
                    Button("Cancel") { model.onLearn?(spec.name, false) }.buttonStyle(.plain).foregroundStyle(activeTint)
                }
            } else {
                Button { model.onLearn?(spec.name, true) } label: { CompactLabel(title: "Learn", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(activeTint) }
                    .buttonStyle(.plain)
                    .help("Drive this setting from the next MIDI or gamepad control you move or OSC value that changes")
            }
            if choosing {
                if model.driveSources.isEmpty {
                    Text("Open a sound file to drive settings from it.").foregroundStyle(ui.dim)
                }
                ForEach([InspectorModel.Source(address: "", label: "None")] + model.driveSources, id: \.address) { source in
                    let chosen = sameSource(source.address, drive?.source ?? "")
                    Button {
                        choosing = false
                        if source.address.isEmpty {
                            model.onDrive?(spec.name, nil)
                        } else {
                            let isUnboundedTime = spec.unbounded && (source.address.hasPrefix("/time/master/") || source.label.hasSuffix("(time)"))
                            let defaultLow = isUnboundedTime ? 0.0 : fullRange.lowerBound
                            let defaultHigh = isUnboundedTime ? 1.0 : fullRange.upperBound
                            var d = drive ?? InspectorModel.Drive(source: source.address, low: defaultLow, high: defaultHigh)
                            d.source = source.address
                            model.onDrive?(spec.name, d)
                        }
                    } label: {
                        HStack {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).opacity(chosen ? 1 : 0)
                            Text(source.label)
                            Spacer()
                        }
                        .foregroundStyle(chosen ? activeTint : ui.text)
                        .padding(.vertical, 1).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let drive {
                if let macro = Bus.macroName(drive.source) {
                    labeledSlider("Macro (\(macro))", value: model.macros[macro] ?? 0, in: 0...1, suffix: "") { model.onMacro?(macro, $0) }
                }
                if let rate = Self.lfoRate(drive.source) {
                    labeledSlider("Rate", value: rate, in: 0.01...20, suffix: " Hz") { hz in
                        send { $0.source = Self.lfoAddress(drive.source, hz: hz) }
                    }
                }
                if drive.source.hasPrefix("/time/clock/") {
                    labeledSlider("Tempo", value: model.bpm, in: 20...300, suffix: " BPM") { model.onTempo?($0) }
                }
                if hasRange {
                    HStack {
                        Text("Range").foregroundStyle(ui.dim)
                        Spacer()
                        NumberBox(value: drive.low, range: fullRange, width: 56, step: spec.step, unbounded: spec.unbounded) { value in send { $0.low = value } }
                        Text("to").foregroundStyle(ui.dim)
                        NumberBox(value: drive.high, range: fullRange, width: 56, step: spec.step, unbounded: spec.unbounded) { value in send { $0.high = value } }
                    }
                }
                labeledSlider("Smooth", value: drive.smooth, in: 0...2, suffix: " s") { v in send { $0.smooth = v } }
                labeledSlider("Spring", value: drive.spring, in: 0...5, suffix: "") { v in send { $0.spring = v } }
                labeledSlider("Hold", value: drive.hold, in: 0...2, suffix: " s") { v in send { $0.hold = v } }
                labeledSlider("Steps", value: Double(drive.quantize), in: 0...16, suffix: "", step: 1) { v in
                    let q = Int(v.rounded())
                    send { $0.quantize = q < 2 ? 0 : q }
                }
                labeledSlider("Curve", value: drive.curve, in: 0.25...4, suffix: "") { v in send { $0.curve = v } }
                HStack {
                    Text("Invert").foregroundStyle(ui.dim)
                    Spacer()
                    CheckBox(isOn: drive.invert, tint: activeTint) { send { $0.invert.toggle() } }.accessibilityLabel("Invert")
                }
            }
            Rectangle().fill(ui.line).frame(height: 1)
            HStack {
                Text("Send as OSC").foregroundStyle(ui.dim)
                Spacer()
                TextField("", text: $oscAddress, prompt: Text("/krama/\(spec.name)").foregroundStyle(ui.faint))
                    .labelsHidden().frame(width: 130)
                    .textFieldStyle(LineFieldStyle())
                    .onSubmit { model.onOSCSend?(spec.name, oscAddress) }
                if model.oscSends[spec.name] != nil {
                    IconButton(systemName: "xmark", help: "Stop sending") { oscAddress = ""; model.onOSCSend?(spec.name, "") }
                }
            }
            .onAppear { oscAddress = model.oscSends[spec.name] ?? "" }
            .onChange(of: model.oscSends[spec.name]) { _, new in oscAddress = new ?? "" }
        }
        .padding(.leading, 10).padding(.vertical, 4)
        .overlay(alignment: .leading) { Rectangle().fill(activeTint).frame(width: 2) }  // a line, not a box
    }

    /// An LFO's speed from its address `/lfo/<shape>/<hz>`; nil for other sources.
    static func lfoRate(_ address: String) -> Double? {
        let parts = address.split(separator: "/")
        return parts.count == 3 && parts[0] == "lfo" ? Double(parts[2]) : nil
    }
    static func lfoAddress(_ address: String, hz: Double) -> String {
        let parts = address.split(separator: "/")
        return "/lfo/\(parts.count > 1 ? parts[1] : "sine")/\((hz * 1000).rounded() / 1000)"
    }
    /// Same source, an LFO at any speed counting as the same.
    private func sameSource(_ a: String, _ b: String) -> Bool {
        Self.lfoRate(a) != nil && Self.lfoRate(b) != nil ? a.split(separator: "/").dropLast() == b.split(separator: "/").dropLast() : a == b
    }
    private func label(of address: String?) -> String {
        guard let address else { return "None" }
        return model.driveSources.first { sameSource($0.address, address) }?.label ?? address
    }

    private func labeledSlider(_ title: String, value: Double, in range: ClosedRange<Double>, suffix: String,
                               step: Double? = nil, apply: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).foregroundStyle(ui.dim)
                Spacer()
                NumberBox(value: value, range: range, width: 56, step: step, apply: apply)
                if !suffix.isEmpty { Text(suffix.trimmingCharacters(in: .whitespaces)).foregroundStyle(ui.dim) }
            }
            ThinSlider(value: value, range: range, step: step, tint: activeTint) { v, _ in apply(v) }.accessibilityLabel(title)
        }
    }
}

/// Editable text parameter control for expressions (`math.expr`), URLs/JSON paths (`http`), file paths (`lut.file`, `splat.file`, `env3d.hdri_file`), and CSV/JSON tables (`data-table.raw`).
private struct TextSettingRow: View {
    let spec: ParamSpec
    let nodeKind: String
    let value: String
    let ui: UIColors
    let apply: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var isMultiline: Bool { spec.name == "raw" || spec.name == "prompt" }
    private var isFilePath: Bool { spec.name == "file" || spec.name == "hdri_file" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(spec.label)
                    .foregroundStyle(ui.text)
                    .lineLimit(1)
                Spacer()
                if spec.name == "raw" {
                    Button("Load CSV / JSON…") { pickTableFile() }
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.accent)
                        .buttonStyle(.plain)
                } else if isFilePath {
                    if !draft.isEmpty {
                        Button("Clear") {
                            draft = ""
                            apply("")
                        }
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(ui.dim)
                        .buttonStyle(.plain)
                    }
                    Button("Browse…") { pickAssetFile() }
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.accent)
                        .buttonStyle(.plain)
                }
            }
            if isMultiline {
                TextEditor(text: $draft)
                    .font(.system(size: 10.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .foregroundStyle(ui.text)
                    .padding(4)
                    .frame(height: 68)
                    .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(focused ? ui.accent : ui.line, lineWidth: 1))
                    .focused($focused)
                    .onChange(of: draft) { _, new in
                        if new != value { apply(new) }
                    }
            } else {
                TextField("", text: $draft, prompt: Text(placeholder).foregroundStyle(ui.faint))
                    .labelsHidden()
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ui.text)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(focused ? ui.accent : ui.line, lineWidth: 1))
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit { commit() }
                    .onChange(of: draft) { _, new in
                        if new != value { apply(new) }
                    }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { commit() }
                    }
            }
        }
        .onAppear { draft = value }
        .onChange(of: value) { _, new in
            if !focused, draft != new { draft = new }
        }
    }

    private var placeholder: String {
        switch spec.name {
        case "expr": "(a + b) * 0.5"
        case "url": "https://api.example.com/data.json"
        case "json_path": "data.0.value"
        case "file":
            switch nodeKind {
            case "lut": "Select a .cube file…"
            case "splat": "Select a .splat or 3DGS .ply file…"
            default: "Select file…"
            }
        case "hdri_file": "Select a .hdr / .exr / image file…"
        default: ""
        }
    }

    private func commit() {
        if draft != value { apply(draft) }
    }

    private func pickAssetFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        switch (nodeKind, spec.name) {
        case ("lut", "file"):
            panel.title = "Choose .cube 3D LUT"
            if let cubeType = UTType(filenameExtension: "cube") {
                panel.allowedContentTypes = [cubeType]
            }
        case ("splat", "file"):
            panel.title = "Choose Gaussian Splat (.splat / .ply)"
            let types = ["splat", "ply"].compactMap { UTType(filenameExtension: $0) }
            if !types.isEmpty { panel.allowedContentTypes = types }
        case (_, "hdri_file"):
            panel.title = "Choose HDRI / Environment Image"
            let types = ["hdr", "exr", "png", "jpg", "jpeg", "tif", "tiff", "heic"].compactMap { UTType(filenameExtension: $0) }
            if !types.isEmpty { panel.allowedContentTypes = types }
        default:
            panel.title = "Choose File"
        }
        if panel.runModal() == .OK, let url = panel.url {
            draft = url.path
            apply(url.path)
        }
    }

    private func pickTableFile() {
        let panel = NSOpenPanel()
        panel.title = "Load CSV or JSON Table"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if let content = try? panel.runModal() == .OK ? panel.url.map({ try String(contentsOf: $0, encoding: .utf8) }) : nil {
            draft = content
            apply(content)
        }
    }
}

/// Interactive multi-stop gradient bar for `RampNode.stops`, synced with `start_color` / `end_color`.
private struct GradientStopsEditor: View {
    let value: String
    let ui: UIColors
    let apply: (String) -> Void
    @State private var selectedIndex = 0
    @State private var draggingIndex: Int?

    private var stops: [RampNode.Stop] {
        RampNode.parseStops(value)
    }

    private var activeIndex: Int {
        min(max(selectedIndex, 0), max(0, stops.count - 1))
    }

    var body: some View {
        let list = stops
        let sel = activeIndex
        let selectedStop = list[sel]
        let gradientStops = list.map { stop in
            Gradient.Stop(color: Color(.sRGB, red: stop.color.r, green: stop.color.g, blue: stop.color.b, opacity: stop.color.a),
                          location: stop.position)
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Gradient Stops")
                    .foregroundStyle(ui.text)
                Spacer()
                Text("\(list.count)/\(RampNode.maxStops)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(ui.dim)
                Button("+") { addMidStop(in: list, near: sel) }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ui.text)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(ui.control, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                    .buttonStyle(.plain)
                    .disabled(list.count >= RampNode.maxStops)
                    .help("Add a color stop")
                Button("−") { removeStop(at: sel, in: list) }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(list.count > 2 ? ui.text : ui.faint)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(ui.control, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
                    .buttonStyle(.plain)
                    .disabled(list.count <= 2)
                    .help("Remove selected stop")
            }

            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(LinearGradient(stops: gradientStops, startPoint: .leading, endPoint: .trailing))
                        .frame(height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                        .padding(.top, 5)

                    ForEach(Array(list.enumerated()), id: \.offset) { idx, stop in
                        let isSel = idx == sel
                        let x = CGFloat(stop.position) * (w - 10) + 5
                        VStack(spacing: 0) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color(.sRGB, red: stop.color.r, green: stop.color.g, blue: stop.color.b, opacity: stop.color.a))
                                .frame(width: 10, height: 10)
                                .overlay(RoundedRectangle(cornerRadius: 2).stroke(isSel ? ui.accent : .white, lineWidth: isSel ? 1.8 : 1))
                            Rectangle()
                                .fill(isSel ? ui.accent : .white.opacity(0.8))
                                .frame(width: 1.5, height: 14)
                        }
                        .position(x: x, y: 12)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            if draggingIndex == nil {
                                if let hit = nearestHandle(x: drag.startLocation.x, width: w, in: list) {
                                    draggingIndex = hit
                                    selectedIndex = hit
                                } else if list.count < RampNode.maxStops {
                                    let pos = min(max(Double((drag.startLocation.x - 5) / max(w - 10, 1)), 0), 1)
                                    let c = sampleColor(at: pos, in: list)
                                    var next = list + [RampNode.Stop(position: pos, color: c)]
                                    next.sort { $0.position < $1.position }
                                    let inserted = next.firstIndex(where: { abs($0.position - pos) < 1e-6 }) ?? 0
                                    draggingIndex = inserted
                                    selectedIndex = inserted
                                    apply(RampNode.formatStops(next))
                                    return
                                }
                            }
                            if let active = draggingIndex, list.indices.contains(active) {
                                let pos = min(max(Double((drag.location.x - 5) / max(w - 10, 1)), 0), 1)
                                var tagged = list.enumerated().map { ($0.offset, $0.element) }
                                tagged[active].1.position = pos
                                tagged.sort { $0.1.position < $1.1.position }
                                if let newIdx = tagged.firstIndex(where: { $0.0 == active }) {
                                    draggingIndex = newIdx
                                    selectedIndex = newIdx
                                }
                                apply(RampNode.formatStops(tagged.map(\.1)))
                            }
                        }
                        .onEnded { _ in draggingIndex = nil }
                )
            }
            .frame(height: 28)

            HStack(spacing: 6) {
                Text("Stop \(sel + 1)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ui.dim)
                ColorPicker("", selection: Binding(
                    get: { Color(.sRGB, red: selectedStop.color.r, green: selectedStop.color.g, blue: selectedStop.color.b, opacity: selectedStop.color.a) },
                    set: { new in
                        guard let c = NSColor(new).usingColorSpace(.sRGB) else { return }
                        var next = list
                        next[sel].color = KramaCore.RGBColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent)
                        apply(RampNode.formatStops(next))
                    }), supportsOpacity: true)
                .labelsHidden()
                Text(selectedStop.color.hexRGBA)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(ui.dim)
                Spacer()
                Text("Pos")
                    .font(.system(size: 10))
                    .foregroundStyle(ui.dim)
                NumberBox(value: selectedStop.position, range: 0...1, width: 52) { nextPos in
                    var tagged = list.enumerated().map { ($0.offset, $0.element) }
                    tagged[sel].1.position = nextPos
                    tagged.sort { $0.1.position < $1.1.position }
                    if let newIdx = tagged.firstIndex(where: { $0.0 == sel }) { selectedIndex = newIdx }
                    apply(RampNode.formatStops(tagged.map(\.1)))
                }
            }
        }
    }

    private func nearestHandle(x: CGFloat, width: CGFloat, in list: [RampNode.Stop]) -> Int? {
        var best: (idx: Int, dist: CGFloat)?
        for (idx, stop) in list.enumerated() {
            let hx = CGFloat(stop.position) * (width - 10) + 5
            let d = abs(hx - x)
            if d <= 10, best == nil || d < best!.dist {
                best = (idx, d)
            }
        }
        return best?.idx
    }

    private func addMidStop(in list: [RampNode.Stop], near sel: Int) {
        guard list.count < RampNode.maxStops else { return }
        let nextIdx = sel + 1 < list.count ? sel + 1 : max(0, sel - 1)
        let pos = 0.5 * (list[sel].position + list[nextIdx].position)
        let col = sampleColor(at: pos, in: list)
        var next = list + [RampNode.Stop(position: pos, color: col)]
        next.sort { $0.position < $1.position }
        selectedIndex = next.firstIndex(where: { abs($0.position - pos) < 1e-6 }) ?? sel
        apply(RampNode.formatStops(next))
    }

    private func removeStop(at sel: Int, in list: [RampNode.Stop]) {
        guard list.count > 2, list.indices.contains(sel) else { return }
        var next = list
        next.remove(at: sel)
        selectedIndex = min(sel, next.count - 1)
        apply(RampNode.formatStops(next))
    }

    private func sampleColor(at pos: Double, in list: [RampNode.Stop]) -> KramaCore.RGBColor {
        guard list.count >= 2 else { return list.first?.color ?? KramaCore.RGBColor(r: 1, g: 1, b: 1) }
        if pos <= list[0].position { return list[0].color }
        if pos >= list[list.count - 1].position { return list[list.count - 1].color }
        for i in 0..<(list.count - 1) where pos <= list[i + 1].position {
            let s1 = list[i], s2 = list[i + 1]
            let f = (pos - s1.position) / max(s2.position - s1.position, 1e-5)
            return KramaCore.RGBColor(
                r: s1.color.r + (s2.color.r - s1.color.r) * f,
                g: s1.color.g + (s2.color.g - s1.color.g) * f,
                b: s1.color.b + (s2.color.b - s1.color.b) * f,
                a: s1.color.a + (s2.color.a - s1.color.a) * f
            )
        }
        return list.last!.color
    }
}

/// Numbers as the inspector shows them: whole numbers plain, others with up to 3 decimals
/// (so a 0–0.05 setting reads 0.012, not 0.01), trailing zeros dropped.
enum SettingRowFormat {
    static func format(_ v: Double) -> String {
        guard v.isFinite else { return String(v) }
        if abs(v) >= 1e15 { return String(format: "%.6g", v) }
        if abs(v - v.rounded()) < 0.0005 { return String(Int(clampingRounded: v)) }
        var text = String(format: "%.3f", v)
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }
}

/// The typed number box beside every slider (KRAMA_SPEC.md: every number can be typed).
/// Enter or leaving the box applies it; the number is pulled into `range`; a comma counts
/// as a decimal point; text that is not a number puts the value back. Until something is
/// typed it follows `value`, also while selected, so a slider moved next to it shows.
struct NumberBox: View {
    let value: Double
    let range: ClosedRange<Double>
    var width: CGFloat = 64
    var step: Double? = nil
    var unbounded: Bool = false
    let apply: (Double) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .font(.system(size: 11).monospacedDigit())
            .textFieldStyle(LineFieldStyle())
            .frame(width: width)
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { if !focused { commit() } }
            .onAppear { text = SettingRowFormat.format(value) }
            // Keep the numeric readout synced whenever the user is not actively typing in the box.
            .onChange(of: value) { _, new in if !focused { text = SettingRowFormat.format(new) } }
    }

    private func commit() {
        guard text != SettingRowFormat.format(value) else { return }  // untouched: the box shows 3 decimals of a longer value
        if let typed = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")), typed.isFinite {
            var snapped = typed
            if let step, step > 0 { snapped = (snapped / step).rounded() * step }
            let clamped = unbounded ? snapped : min(max(snapped, range.lowerBound), range.upperBound)
            text = SettingRowFormat.format(clamped)
            if clamped != value { apply(clamped) }
        } else {
            text = SettingRowFormat.format(value)
        }
    }
}
