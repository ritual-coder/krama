import AppKit
import KramaCore
import SwiftUI

/// The UI's 4-tier studio surface palette, dual accents, section bands and semantic node
/// category colours, worked out from the active theme + config (Options 1A, 1B, 2A/2B, 4A).
struct UIColors: Equatable {
    var text, dim, faint: Color
    var chassis, surface, panel, raised, control, line: Color
    var accent, secondaryAccent: Color
    var bandInputs, bandShader, bandDrawing, bandHistory: Color
    var catShader, catVideo, catImage, catAudio, catLiveIO, catTerminal, catCode, catDocument: Color
    let statusDanger = Color(.sRGB, red: 0.96, green: 0.34, blue: 0.34)
    let statusWarning = Color(.sRGB, red: 0.96, green: 0.56, blue: 0.22)
    let statusSuccess = Color(.sRGB, red: 0.22, green: 0.82, blue: 0.48)
    var palette: Theme.Palette
    var nodeColorMode: KramaConfig.NodeColorMode
    var compactMode: Bool
    var dark: Bool

    var fullCategoryCoding: Bool { nodeColorMode == .full }

    init(_ config: KramaConfig, darkMode: Bool = false) {
        let pal = config.theme.palette(terminal: config.terminal, darkMode: config.theme == .system ? darkMode : config.terminal.background.isDark)
        self.init(palette: pal, nodeColorMode: config.nodeColorMode, compactMode: config.compactMode)
    }

    init(_ t: KramaConfig.Terminal, nodeColorMode: KramaConfig.NodeColorMode = .full, compactMode: Bool = false) {
        let pal = Theme.custom.palette(terminal: t, darkMode: t.background.isDark)
        self.init(palette: pal, nodeColorMode: nodeColorMode, compactMode: compactMode)
    }

    init(palette pal: Theme.Palette, nodeColorMode: KramaConfig.NodeColorMode = .full, compactMode: Bool = false) {
        func c(_ x: KramaCore.RGBColor) -> Color { Color(.sRGB, red: x.r, green: x.g, blue: x.b) }
        palette = pal
        self.nodeColorMode = nodeColorMode
        self.compactMode = compactMode
        chassis = c(pal.chassis)
        surface = c(pal.surface)
        panel = c(pal.panel)
        raised = c(pal.raised)
        control = c(pal.control)
        line = c(pal.line)
        text = c(pal.text)
        dim = c(pal.dim)
        faint = c(pal.faint)
        accent = c(pal.accent)
        secondaryAccent = c(pal.secondaryAccent)
        bandInputs = c(pal.bandInputs)
        bandShader = c(pal.bandShader)
        bandDrawing = c(pal.bandDrawing)
        bandHistory = c(pal.bandHistory)
        catShader = c(pal.catShader)
        catVideo = c(pal.catVideo)
        catImage = c(pal.catImage)
        catAudio = c(pal.catAudio)
        catLiveIO = c(pal.catLiveIO)
        catTerminal = c(pal.catTerminal)
        catCode = c(pal.catCode)
        catDocument = c(pal.catDocument)
        dark = pal.isDark
    }

    func categoryColor(for kind: String) -> Color {
        let rgb = palette.categoryColor(for: kind)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    func patchbayCategoryColor(for category: Theme.PatchbayNodeCategory) -> Color {
        let rgb = palette.patchbayCategoryColor(for: category)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    func patchbayCategoryColor(forKind kind: String) -> Color {
        let rgb = palette.patchbayCategoryColor(forKind: kind)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    /// Semantic wire colour for Patchbay connections (KRAMA_SPEC.md section 5.2 / 11.4).
    func wireColor(for type: WireType) -> Color {
        switch type {
        case .texture: return catVideo
        case .signal: return catAudio
        case .geometry: return catShader
        case .data: return catDocument
        }
    }

    /// The accent as a colour value, also for the AppKit panels.
    static func accent(_ t: KramaConfig.Terminal) -> KramaCore.RGBColor {
        let s = t.selection, grey = max(s.r, s.g, s.b) - min(s.r, s.g, s.b) < 0.08
        return grey ? t.foreground : s.mixed(with: t.foreground, 0.45)
    }
}

private struct UIColorsKey: EnvironmentKey {
    static let defaultValue = UIColors(KramaConfig())
}

extension EnvironmentValues {
    var ui: UIColors {
        get { self[UIColorsKey.self] }
        set { self[UIColorsKey.self] = newValue }
    }
}

/// Renders an SF Symbol + text label normally, or only the SF Symbol when `ui.compactMode` is active.
struct CompactLabel: View {
    let title: String
    let systemImage: String
    var spacing: CGFloat = 4
    var iconFont: Font? = nil
    @Environment(\.ui) private var ui

    var body: some View {
        Group {
            if ui.compactMode {
                if let iconFont {
                    Image(systemName: systemImage).font(iconFont)
                } else {
                    Image(systemName: systemImage)
                }
            } else {
                HStack(spacing: spacing) {
                    if let iconFont {
                        Image(systemName: systemImage).font(iconFont)
                    } else {
                        Image(systemName: systemImage)
                    }
                    Text(title).lineLimit(1)
                }
            }
        }
        .accessibilityLabel(title)
    }
}

/// A section's title in small capitals on a tinted band with a 3pt left accent bar (Option 1B).
struct SectionHeader<Trailing: View>: View {
    let title: String
    @Binding var open: Bool
    var indent: CGFloat = 0
    var bandColor: Color? = nil
    var barColor: Color? = nil
    @ViewBuilder var trailing: Trailing
    @Environment(\.ui) private var ui

    var body: some View {
        let bg = bandColor ?? (indent > 0 ? ui.panel : ui.raised)
        let stripe = barColor ?? (indent > 0 ? ui.line : ui.accent)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { open.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(indent > 0 ? ui.faint : ui.dim)
                        Text(title.uppercased())
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(indent > 0 ? ui.dim : ui.text)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(open ? "open" : "closed")
                trailing
            }
            .padding(.leading, 10 + indent).padding(.trailing, 10)
            .background(bg)
            .overlay(alignment: .leading) {
                if indent == 0 {
                    Rectangle().fill(stripe).frame(width: 3)
                }
            }
            Rectangle().fill(ui.line).frame(height: 1)
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String, open: Binding<Bool>, indent: CGFloat = 0, bandColor: Color? = nil, barColor: Color? = nil) {
        self.init(title: title, open: open, indent: indent, bandColor: bandColor, barColor: barColor) { EmptyView() }
    }
}

/// A slider drawn inside a dark recessed chassis well with proportional colour fill and a
/// crisp thumb handle (Option 1B). Option-clicking or double-clicking resets to default.
struct ThinSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var tint: Color? = nil
    var onReset: (() -> Void)? = nil
    let onChange: (Double, Bool) -> Void
    @State private var hovered = false
    @State private var didReset = false
    @Environment(\.ui) private var ui

    var body: some View {
        let activeTint = tint ?? ui.accent
        GeometryReader { geo in
            let span = range.upperBound - range.lowerBound
            let fraction = span > 0 ? min(max((value - range.lowerBound) / span, 0), 1) : 0
            let x = geo.size.width * fraction
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(ui.chassis)
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(ui.line, lineWidth: 1))
                    .frame(height: 8)
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(activeTint.opacity(hovered ? 0.50 : 0.36))
                        .frame(width: max(0, x), height: 6)
                    Rectangle()
                        .fill(activeTint)
                        .frame(width: max(0, x), height: 2)
                }
                .padding(.horizontal, 1)
                RoundedRectangle(cornerRadius: 1)
                    .fill(hovered ? ui.text : ui.text.opacity(0.9))
                    .frame(width: 3, height: 12)
                    .offset(x: min(max(x - 1.5, 0), max(0, geo.size.width - 3)))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if let onReset, NSEvent.modifierFlags.contains(.option) {
                        if !didReset { didReset = true; onReset() }
                        return
                    }
                    if onReset != nil, (NSApp.currentEvent?.clickCount ?? 1) >= 2,
                       hypot(drag.translation.width, drag.translation.height) < 3 {
                        if !didReset { didReset = true; onReset?() }
                        return
                    }
                    didReset = false
                    onChange(value(at: drag.location.x, width: geo.size.width), true)
                }
                .onEnded { drag in
                    if didReset || (onReset != nil && NSEvent.modifierFlags.contains(.option)) {
                        didReset = false
                        return
                    }
                    if onReset != nil, (NSApp.currentEvent?.clickCount ?? 1) >= 2,
                       hypot(drag.translation.width, drag.translation.height) < 3 {
                        onReset?()
                        return
                    }
                    onChange(value(at: drag.location.x, width: geo.size.width), false)
                })
            .simultaneousGesture(TapGesture(count: 2).onEnded { onReset?() })
        }
        .frame(height: 13)
        .accessibilityElement()
        .accessibilityValue(SettingRowFormat.format(value))
        .accessibilityAdjustableAction { direction in
            let inc = step ?? (range.upperBound - range.lowerBound) / 100
            let next = value + (direction == .increment ? inc : -inc)
            onChange(snap(next), false)
        }
    }

    private func snap(_ v: Double) -> Double {
        var out = v
        if let step, step > 0 { out = (out / step).rounded() * step }
        return min(max(out, range.lowerBound), range.upperBound)
    }

    private func value(at x: CGFloat, width: CGFloat) -> Double {
        let fraction = width > 0 ? min(max(Double(x / width), 0), 1) : 0
        return snap(range.lowerBound + fraction * (range.upperBound - range.lowerBound))
    }
}

/// A small square check box in a recessed chassis well, tinted when active.
struct CheckBox: View {
    let isOn: Bool
    var tint: Color? = nil
    let toggle: () -> Void
    @Environment(\.ui) private var ui

    var body: some View {
        let activeTint = tint ?? ui.accent
        Button(action: toggle) {
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(isOn ? activeTint.opacity(0.20) : ui.chassis)
                    .frame(width: 14, height: 14)
                RoundedRectangle(cornerRadius: 3)
                    .stroke(isOn ? activeTint : ui.line, lineWidth: 1)
                    .frame(width: 14, height: 14)
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(activeTint)
                }
            }
            .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOn ? "on" : "off")
    }
}

/// Segmented control in a recessed chassis well: the chosen option gets a tinted pill.
struct Segments: View {
    let options: [String]
    let selected: String
    var tint: Color? = nil
    let choose: (String) -> Void
    @Environment(\.ui) private var ui

    var body: some View {
        let activeTint = tint ?? ui.accent
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selected
                Button { choose(option) } label: {
                    Text(option)
                        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? ui.text : ui.dim)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(isSelected ? activeTint.opacity(0.24) : Color.clear, in: RoundedRectangle(cornerRadius: 2.5))
                        .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(isSelected ? activeTint : Color.clear, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
    }
}

/// The small "MOD" tag beside a setting: pill well in secondary accent when active.
struct ModTag: View {
    let active: Bool
    var tint: Color? = nil
    let action: () -> Void
    @Environment(\.ui) private var ui

    var body: some View {
        let activeTint = tint ?? ui.secondaryAccent
        Button(action: action) {
            Text("MOD")
                .font(.system(size: 8, weight: .bold)).tracking(0.5)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(active ? activeTint : ui.faint)
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(active ? activeTint.opacity(0.18) : ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(active ? activeTint : ui.line, lineWidth: 1))
                .fixedSize()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// A small icon button in the dim text colour, brightening on hover.
struct IconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.ui) private var ui

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 10)).foregroundStyle(hovered ? ui.text : ui.dim)
                .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A text field drawn in a subtle underline or well, in the theme's colours.
struct LineFieldStyle: TextFieldStyle {
    @Environment(\.ui) private var ui
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .foregroundStyle(ui.text)
            .padding(.bottom, 2)
            .overlay(alignment: .bottom) { Rectangle().fill(ui.line).frame(height: 1) }
    }
}

/// A choice shown as a recessed chassis well with the current value; clicking it opens the
/// options inline just below (not a pop-up menu: those break in full screen on a second display).
struct InlineChooser: View {
    let label: String
    let options: [(value: String, title: String)]
    let selected: String
    var valueColor: Color? = nil
    var tint: Color? = nil
    let choose: (String) -> Void
    @State private var open = false
    @Environment(\.ui) private var ui

    var body: some View {
        let activeTint = tint ?? ui.accent
        VStack(alignment: .leading, spacing: 3) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    Text(label).foregroundStyle(ui.dim)
                    Spacer()
                    HStack(spacing: 6) {
                        Text(options.first { $0.value == selected }?.title ?? selected)
                            .foregroundStyle(valueColor ?? ui.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(open ? 180 : 0))
                            .foregroundStyle(ui.dim)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(open ? activeTint : ui.line, lineWidth: 1))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(options, id: \.value) { option in
                        Button {
                            open = false
                            if option.value != selected { choose(option.value) }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).opacity(option.value == selected ? 1 : 0)
                                Text(option.title)
                                Spacer()
                            }
                            .foregroundStyle(option.value == selected ? activeTint : ui.text)
                            .padding(.vertical, 2).padding(.horizontal, 6)
                            .background(option.value == selected ? activeTint.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(activeTint.opacity(0.45), lineWidth: 1))
            }
        }
    }
}

/// A titled group in Settings: tinted header strip with left accent bar, content, and note.
struct SettingsGroup<Content: View>: View {
    let title: String
    var note: String = ""
    @ViewBuilder var content: Content
    @Environment(\.ui) private var ui

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                HStack {
                    Text(title.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(ui.text)
                    Spacer()
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(ui.raised)
                .overlay(alignment: .leading) { Rectangle().fill(ui.accent).frame(width: 3) }
                Rectangle().fill(ui.line).frame(height: 1)
            }
            content
            if !note.isEmpty { Text(note).font(.system(size: 10)).foregroundStyle(ui.dim).fixedSize(horizontal: false, vertical: true) }
        }
        .font(.system(size: 12))
        .padding(.bottom, 18)
    }
}
