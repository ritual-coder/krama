import KramaCore
import SwiftUI

/// What the status bar along the bottom of the window shows (KRAMA_SPEC.md Phase 3b step 2),
/// refreshed twice a second.
@MainActor @Observable
final class StatusModel {
    var selected = ""
    var panes = 0
    var minimized = 0
    var patchesCount = 0
    var learningTarget: String?
    var studioToolbarVisible = true
    /// Average frame time and GPU time in milliseconds; nil before frames are drawn.
    var frameMs: Double?
    /// Measured presented frames per second over the last 1.0 s window (nil when idle).
    var fps: Double?
    var gpuMs: Double?
    var midiMs: Double?
    var bpm = 120.0
    /// The first sound pane's level (0...1) and name; nil with no sound pane open.
    var level: (name: String, value: Double)?
    var isRecording = false
    var recordingSeconds = 0.0
    var recordingTarget = ""
    var showMode = false
    var isKiosk = false
    var watchdogNote = ""
    var ui = UIColors(KramaConfig().terminal)
    @ObservationIgnored var onCancelLearn: (() -> Void)?
}

/// A thin line of facts in the theme's colours, no boxes: the selected pane, counts and
/// learning state on the left; patches, frame time, FPS, GPU, MIDI and level on the right.
struct StatusBar: View {
    @Bindable var model: StatusModel
    private var ui: UIColors { model.ui }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(ui.line).frame(height: 1)
            HStack(spacing: 14) {
                item("Selected", model.selected.isEmpty ? "none" : model.selected)
                item("Panes", model.minimized > 0 ? "\(model.panes) (\(model.minimized) minimized)" : "\(model.panes)")
                if let target = model.learningTarget {
                    HStack(spacing: 6) {
                        Text("● LEARNING \(target.uppercased())")
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(ui.accent)
                        Button("CANCEL") { model.onCancelLearn?() }
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(ui.text)
                            .buttonStyle(.plain)
                    }
                }
                if model.showMode {
                    Text(model.isKiosk ? "● KIOSK SHOW MODE" : "● SHOW MODE LOCKED")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(Color(.sRGB, red: 0.98, green: 0.56, blue: 0.22))
                }
                if !model.watchdogNote.isEmpty {
                    Text(model.watchdogNote)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(ui.dim)
                        .lineLimit(1)
                }
                if model.isRecording {
                    let secs = Int(model.recordingSeconds.rounded(.down))
                    let clock = String(format: "%d:%02d", secs / 60, secs % 60)
                    Text("● REC \(clock) \(model.recordingTarget)")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(Color(.sRGB, red: 0.96, green: 0.34, blue: 0.34))
                }
                Spacer(minLength: 8)
                if model.patchesCount > 0 { item("Patches", "\(model.patchesCount)") }
                if let fps = model.fps {
                    if let frame = model.frameMs {
                        item("Frame", String(format: "%.1f ms", frame))
                    }
                    item("FPS", String(format: "%.0f", fps))
                } else if model.gpuMs != nil {
                    item("FPS", "Idle")
                }
                if let gpu = model.gpuMs { item("GPU", String(format: "%.1f ms", gpu)) }
                if let midi = model.midiMs { item("MIDI", String(format: "%.0f ms", midi)) }
                if let level = model.level { meter(level.name, level.value) }
                if !model.studioToolbarVisible {
                    item("Tempo", String(format: "%.0f BPM", model.bpm))
                }
            }
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
        }
        .font(.system(size: 10).monospacedDigit())
        .background(ui.raised)
        .environment(\.ui, ui)
    }

    private func item(_ name: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(name.uppercased()).font(.system(size: 9, weight: .bold)).tracking(0.6).foregroundStyle(ui.faint)
            Text(value).foregroundStyle(ui.dim).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// A thin bar that fills with the sound's level, in the audio category colour.
    private func meter(_ name: String, _ value: Double) -> some View {
        HStack(spacing: 4) {
            Text("LEVEL").font(.system(size: 9, weight: .bold)).tracking(0.6).foregroundStyle(ui.faint)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5).fill(ui.chassis).frame(width: 60, height: 5)
                RoundedRectangle(cornerRadius: 1.5).fill(ui.catAudio).frame(width: 60 * min(max(value, 0), 1), height: 5)
            }
            Text(name).foregroundStyle(ui.dim).lineLimit(1).frame(maxWidth: 90, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Level of \(name)")
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
    }

    static let height: CGFloat = 22
}
