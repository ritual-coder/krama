import AppKit
import KramaCore
import SwiftUI

/// Descriptor-generated Control Surface with tactile sliders, toggle pads, choice selectors,
/// colour wells, macro strips, and Max/MSP-style per-pane Presentation Mode (`KRAMA_SPEC.md` Phase 6.4).
struct ControlSurfaceView: View {
    @Bindable var model: ShowDeckModel
    @State private var filterText = ""
    private var ui: UIColors { model.ui }

    private var generatedControls: [ControlSurfaceState.SurfaceControl] {
        let base = model.controlSurface.controls(from: model.nodeSnapshots)
        let q = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.displayLabel.lowercased().contains(q)
                || $0.nodeName.lowercased().contains(q)
                || $0.spec.name.lowercased().contains(q)
        }
    }

    private var focusedSnapshot: ControlSurfaceState.NodeSnapshot? {
        model.nodeSnapshots.first(where: \.isFocused) ?? model.nodeSnapshots.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            Rectangle().fill(ui.line).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.macros.isEmpty {
                        macrosBank
                    }

                    let items = generatedControls
                    if items.isEmpty {
                        emptyState
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 158, maximum: 224), spacing: 8)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(items) { ctrl in
                                ControlSurfaceTile(
                                    control: ctrl,
                                    driveLabel: model.controlDrives[ctrl.id],
                                    ui: ui,
                                    onSet: { val in model.onSetControlParam?(ctrl.nodeName, ctrl.spec.name, val) },
                                    onReset: { model.onResetControlParam?(ctrl.nodeName, ctrl.spec.name) },
                                    onTogglePin: { model.onToggleControlPin?(ctrl.nodeName, ctrl.spec.name) },
                                    onSelectNode: { model.onSelectNode?(ctrl.nodeName) }
                                )
                            }
                        }
                    }
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ui.panel)
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                titleBadge
                scopeSegments.frame(width: 196)
                presentationPill
                Spacer(minLength: 4)
                filterField.frame(width: 96)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    titleBadge
                    Spacer(minLength: 4)
                    presentationPill
                }
                HStack(spacing: 6) {
                    scopeSegments.frame(minWidth: 168, maxWidth: 204)
                    Spacer(minLength: 4)
                    filterField.frame(minWidth: 64, maxWidth: 120)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ui.raised)
    }

    private var titleBadge: some View {
        HStack(spacing: 5) {
            Rectangle().fill(ui.secondaryAccent).frame(width: 3, height: 12)
            Text("CONTROL SURFACE")
                .font(.system(size: 9.5, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(ui.text)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var scopeSegments: some View {
        Segments(
            options: ControlSurfaceState.Scope.allCases.map(\.label),
            selected: model.controlSurface.scope.label,
            tint: ui.secondaryAccent
        ) { chosen in
            if let match = ControlSurfaceState.Scope.allCases.first(where: { $0.label == chosen }) {
                model.onSetSurfaceScope?(match)
            }
        }
    }

    @ViewBuilder
    private var presentationPill: some View {
        if let focused = focusedSnapshot {
            let present = model.controlSurface.isPresentationMode(node: focused.name)
            Button {
                model.onTogglePresentationPane?(focused.name)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: present ? "pin.fill" : "pin").font(.system(size: 9))
                    if !ui.compactMode {
                        Text("\(focused.name): \(present ? "Present" : "All")")
                            .font(.system(size: 10, weight: present ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .foregroundStyle(present ? ui.text : ui.dim)
                .padding(.horizontal, ui.compactMode ? 6 : 7).padding(.vertical, 3)
                .background(present ? ui.accent.opacity(0.20) : ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(present ? ui.accent.opacity(0.85) : ui.line, lineWidth: 1))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 165, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Toggle Presentation Mode for \(focused.name) (show pinned controls only)")
        }
    }

    private var filterField: some View {
        HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 9))
                .foregroundStyle(ui.faint)
                .help("Filter Control Surface controls")
            TextField("", text: $filterText, prompt: Text("Filter…").foregroundStyle(ui.faint))
                .labelsHidden()
                .font(.system(size: 10.5))
                .textFieldStyle(.plain)
            if !filterText.isEmpty {
                Button { filterText = "" } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5))
                        .foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
                .help("Clear filter")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
    }

    private var macrosBank: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("MACROS")
                    .font(.system(size: 8.5, weight: .bold))
                    .tracking(0.7)
                    .foregroundStyle(ui.faint)
                Text("\(model.macros.count)")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(ui.secondaryAccent)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 8)],
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(model.macros.keys.sorted(), id: \.self) { macroName in
                    let val = model.macros[macroName] ?? 0
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("/macro/\(macroName)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ui.secondaryAccent)
                                .lineLimit(1)
                            Spacer()
                            NumberBox(value: val, range: 0...1, width: 46) {
                                model.onSetControlMacro?(macroName, $0)
                            }
                        }
                        ThinSlider(
                            value: val,
                            range: 0...1,
                            tint: ui.secondaryAccent,
                            onReset: { model.onSetControlMacro?(macroName, 0) }
                        ) { next, _ in
                            model.onSetControlMacro?(macroName, next)
                        }
                    }
                    .padding(7)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.secondaryAccent.opacity(0.35), lineWidth: 1))
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.controlSurface.scope == .pinned
                 ? "No controls pinned yet."
                 : "No descriptor controls match the current filter.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ui.text)
            Text(model.controlSurface.scope == .pinned
                 ? "Click the pin icon on any Inspector row or All Panes tile to build a custom show surface."
                 : "Open a shader, mix, video, audio, or cue pane, or clear your search filter.")
                .font(.system(size: 10))
                .foregroundStyle(ui.dim)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.line, lineWidth: 1))
    }
}

private struct ControlSurfaceTile: View {
    let control: ControlSurfaceState.SurfaceControl
    let driveLabel: String?
    let ui: UIColors
    let onSet: (ParamValue) -> Void
    let onReset: () -> Void
    let onTogglePin: () -> Void
    let onSelectNode: () -> Void

    @State private var dragging: Double? = nil

    private var tint: Color { ui.patchbayCategoryColor(forKind: control.nodeKind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Button(action: onSelectNode) {
                    HStack(spacing: 4) {
                        Circle().fill(tint).frame(width: 6, height: 6)
                        Text(control.nodeName)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ui.dim)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Focus pane \(control.nodeName)")

                Spacer(minLength: 2)

                if let driveLabel {
                    Text("← \(driveLabel)")
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(ui.secondaryAccent)
                        .lineLimit(1)
                }

                Button(action: onTogglePin) {
                    Image(systemName: control.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(control.isPinned ? ui.accent : ui.faint)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(control.isPinned ? "Unpin from Control Surface" : "Pin to Control Surface")
            }

            widgetBody
        }
        .padding(8)
        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(control.isPinned ? ui.accent.opacity(0.45) : ui.line, lineWidth: 1)
        )
        .help(control.spec.summary)
    }

    @ViewBuilder
    private var widgetBody: some View {
        switch control.spec.kind {
        case .number(let range):
            let current: Double = {
                if case .float(let v)? = control.value { return v }
                return range.lowerBound
            }()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(control.displayLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.text)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { onReset() }
                    Spacer()
                    NumberBox(value: dragging ?? current, range: range, width: 48, step: control.spec.step, unbounded: control.spec.unbounded) {
                        onSet(.float($0))
                    }
                }
                ThinSlider(
                    value: dragging ?? current,
                    range: range,
                    step: control.spec.step,
                    tint: tint,
                    onReset: { dragging = nil; onReset() }
                ) { next, editing in
                    if control.spec.live {
                        onSet(.float(next))
                        dragging = nil
                    } else if editing {
                        dragging = next
                    } else {
                        onSet(.float(next))
                        dragging = nil
                    }
                }
            }

        case .bool:
            let isOn = control.value == .bool(true)
            Button {
                onSet(.bool(!isOn))
            } label: {
                HStack {
                    Text(control.displayLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isOn ? ui.text : ui.dim)
                        .lineLimit(1)
                    Spacer()
                    Text(isOn ? "ON" : "OFF")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isOn ? tint : ui.faint)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(isOn ? tint.opacity(0.22) : ui.panel, in: RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isOn ? tint.opacity(0.85) : ui.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

        case .choice(let options):
            let current: String = {
                if case .string(let s)? = control.value { return s }
                return options.first ?? ""
            }()
            let useDropdown = options.count > 3 || options.reduce(0) { $0 + $1.count } > 22
            if useDropdown {
                InlineChooser(
                    label: control.displayLabel,
                    options: options.map { ($0, $0) },
                    selected: current,
                    tint: tint
                ) { chosen in
                    onSet(.string(chosen))
                }
                .font(.system(size: 10))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(control.displayLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.text)
                        .lineLimit(1)
                    Segments(options: options, selected: current, tint: tint) { chosen in
                        onSet(.string(chosen))
                    }
                }
            }

        case .color:
            let colorBinding = Binding<Color>(
                get: {
                    if case .string(let hex)? = control.value, let c = KramaCore.RGBColor(hex: hex) {
                        return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a)
                    }
                    return .white
                },
                set: { next in
                    guard let c = NSColor(next).usingColorSpace(.sRGB) else { return }
                    let hex = KramaCore.RGBColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent).hex
                    onSet(.string(hex))
                }
            )
            let hexLabel: String = {
                if case .string(let hex)? = control.value, let c = KramaCore.RGBColor(hex: hex) { return c.hexRGBA }
                return "#FFFFFFFF"
            }()
            HStack {
                Text(control.displayLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ui.text)
                    .lineLimit(1)
                Spacer()
                Text(hexLabel)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(ui.dim)
                ColorPicker("", selection: colorBinding, supportsOpacity: true)
                    .labelsHidden()
            }
        case .text:
            let currentText: String = { if case .string(let s)? = control.value { return s }; return "" }()
            HStack {
                Text(control.displayLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ui.text)
                    .lineLimit(1)
                Spacer()
                Text(currentText.isEmpty ? "—" : currentText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .lineLimit(1)
            }
        }
    }
}
