import AppKit
import Metal
import SwiftUI

/// Cached brand images and version metadata loaded from the app's bundled Resources.
@MainActor
enum KramaBrandAssets {
    static let appIcon: NSImage? = {
        let mainCandidates: [URL?] = [
            Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            Bundle.main.url(forResource: "Krama", withExtension: "icns"),
        ]
        for url in mainCandidates.compactMap({ $0 }) {
            if let img = NSImage(contentsOf: url) { return img }
        }
        let moduleCandidates: [URL?] = [
            Bundle.module.url(forResource: "AppIcon", withExtension: "png", subdirectory: "Resources"),
            Bundle.module.url(forResource: "Krama", withExtension: "icns", subdirectory: "Resources"),
            Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
            Bundle.module.url(forResource: "Krama", withExtension: "icns"),
        ]
        for url in moduleCandidates.compactMap({ $0 }) {
            if let img = NSImage(contentsOf: url) { return img }
        }
        return nil
    }()

    static let logoMark: NSImage? = {
        if let url = Bundle.main.url(forResource: "KramaMark", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let moduleCandidates: [URL?] = [
            Bundle.module.url(forResource: "KramaMark", withExtension: "png", subdirectory: "Resources"),
            Bundle.module.url(forResource: "KramaMark", withExtension: "png"),
        ]
        for url in moduleCandidates.compactMap({ $0 }) {
            if let img = NSImage(contentsOf: url) { return img }
        }
        return appIcon
    }()

    static let versionString: String = {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return v
        }
        return "0.1.2"
    }()

    static let gpuName: String = {
        MTLCreateSystemDefaultDevice()?.name ?? "Apple Silicon GPU"
    }()

    static let osVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
    }()
}

/// Custom About Krama panel styled with the active studio theme.
struct KramaAboutView: View {
    let ui: UIColors
    private let capabilities = ["Metal", "ISF / GLSL", "Patchbay", "3D Stage", "Show Deck", "Local AI"]

    var body: some View {
        VStack(spacing: 14) {
            if let icon = KramaBrandAssets.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 84, height: 84)
                    .shadow(color: .black.opacity(ui.dark ? 0.45 : 0.18), radius: 10, y: 4)
            }

            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text("Krama")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(ui.text)
                    Text("v\(KramaBrandAssets.versionString)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ui.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ui.accent.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(ui.accent.opacity(0.45), lineWidth: 1))
                }

                Text("Terminal-native GPU creative studio for Apple Silicon")
                    .font(.system(size: 12))
                    .foregroundStyle(ui.dim)
                    .multilineTextAlignment(.center)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(capabilities, id: \.self) { cap in
                    Text(cap)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(ui.text.opacity(0.88))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(ui.chassis, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))
                }
            }
            .padding(.top, 2)

            Rectangle()
                .fill(ui.line)
                .frame(height: 1)

            HStack(spacing: 6) {
                Circle()
                    .fill(ui.statusSuccess)
                    .frame(width: 6, height: 6)
                Text(KramaBrandAssets.gpuName)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .lineLimit(1)
                Spacer()
                Text(KramaBrandAssets.osVersion)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(ui.faint)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .frame(width: 340)
        .background(ui.panel)
    }
}

@MainActor
func makeAboutWindow(ui: UIColors) -> NSWindow {
    let hosting = NSHostingController(rootView: KramaAboutView(ui: ui))
    let window = NSWindow(contentViewController: hosting)
    window.title = "About Krama"
    window.styleMask = [.titled, .closable, .fullSizeContentView]
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isMovableByWindowBackground = true
    window.isReleasedWhenClosed = false
    window.standardWindowButton(.miniaturizeButton)?.isHidden = true
    window.standardWindowButton(.zoomButton)?.isHidden = true
    window.appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
    window.center()
    return window
}
