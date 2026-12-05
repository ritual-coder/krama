import AppKit
import Foundation
import KramaCore
import SwiftUI

/// Live state driving both Settings → Software Updates and the floating update reminder panel.
@MainActor @Observable
final class KramaUpdateState {
    var currentVersion: String = KramaBrandAssets.versionString
    var availableRelease: KramaReleaseInfo?
    var isChecking = false
    var isInstalling = false
    var installProgress: Double = 0
    var installPhase: String = ""
    var statusMessage: String = ""
    var errorMessage: String?
    var installCompleteMessage: String?

    @ObservationIgnored var onInstall: ((KramaReleaseInfo) -> Void)?
    @ObservationIgnored var onRemindLater: (() -> Void)?
    @ObservationIgnored var onSkipVersion: ((KramaReleaseInfo) -> Void)?
    @ObservationIgnored var onOpenReleasePage: ((URL) -> Void)?
}

/// Floating update reminder window shown when `autoCheckUpdates` is on and `autoInstallUpdates` is off
/// (or while an update is actively downloading/installing).
struct KramaUpdateReminderView: View {
    @Bindable var state: KramaUpdateState
    let ui: UIColors

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let icon = KramaBrandAssets.appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 52, height: 52)
                        .shadow(color: .black.opacity(ui.dark ? 0.45 : 0.18), radius: 6, y: 2)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(state.isInstalling ? "Installing Krama Update…" : "New Version of Krama Available")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(ui.text)

                    if let release = state.availableRelease {
                        HStack(spacing: 6) {
                            Text("v\(state.currentVersion)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(ui.dim)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(ui.faint)
                            Text("v\(release.version.description)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(ui.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ui.accent.opacity(0.16), in: Capsule())
                                .overlay(Capsule().stroke(ui.accent.opacity(0.5), lineWidth: 1))
                            if let size = release.formattedSize {
                                Text(size)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(ui.faint)
                            }
                        }
                    }
                }
                Spacer()
            }

            if let release = state.availableRelease {
                VStack(alignment: .leading, spacing: 5) {
                    Text("WHAT'S NEW")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(ui.faint)

                    ScrollView {
                        Text(release.notes.isEmpty ? "Release \(release.tagName) is ready to install." : release.notes)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ui.text.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .frame(height: 128)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.line, lineWidth: 1))
                }
            }

            if state.isInstalling {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: state.installProgress, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(ui.accent)
                    HStack {
                        Text(state.installPhase.isEmpty ? "Downloading update…" : state.installPhase)
                            .font(.system(size: 11))
                            .foregroundStyle(ui.dim)
                        Spacer()
                        Text("\(Int((state.installProgress * 100).rounded()))%")
                            .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                            .foregroundStyle(ui.faint)
                    }
                }
            } else if let done = state.installCompleteMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ui.statusSuccess)
                    Text(done)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ui.text)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ui.statusSuccess.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.statusSuccess.opacity(0.4), lineWidth: 1))
            } else if let err = state.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ui.statusWarning)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(ui.text)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ui.statusWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.statusWarning.opacity(0.4), lineWidth: 1))
            }

            Rectangle()
                .fill(ui.line)
                .frame(height: 1)

            HStack(spacing: 8) {
                if let release = state.availableRelease, !state.isInstalling {
                    Button("Skip Version") {
                        state.onSkipVersion?(release)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(ui.faint)

                    Button("GitHub") {
                        state.onOpenReleasePage?(release.htmlURL)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(ui.secondaryAccent)
                }

                Spacer()

                if !state.isInstalling {
                    Button("Remind Me Later") {
                        state.onRemindLater?()
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ui.raised, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ui.line, lineWidth: 1))
                    .buttonStyle(.plain)
                    .foregroundStyle(ui.text)

                    if let release = state.availableRelease {
                        Button(release.dmgDownloadURL != nil ? "Install Update" : "Open Release") {
                            state.onInstall?(release)
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(ui.accent, in: RoundedRectangle(cornerRadius: 5))
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(width: 440)
        .background(ui.panel)
    }
}

@MainActor
func makeUpdateWindow(state: KramaUpdateState, ui: UIColors) -> NSPanel {
    let hosting = NSHostingController(rootView: KramaUpdateReminderView(state: state, ui: ui))
    let panel = NSPanel(contentViewController: hosting)
    panel.title = "Krama Update Available"
    panel.styleMask = [.titled, .closable, .fullSizeContentView, .nonactivatingPanel]
    panel.titlebarAppearsTransparent = true
    panel.titleVisibility = .hidden
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.isMovableByWindowBackground = true
    panel.isReleasedWhenClosed = false
    panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
    panel.standardWindowButton(.zoomButton)?.isHidden = true
    panel.appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
    panel.center()
    return panel
}

/// Downloads a GitHub Release `.dmg`, mounts it, and either swaps the running `Krama.app` bundle
/// in place + relaunches, or opens the mounted disk image when running outside a `.app` bundle.
enum KramaUpdateInstaller {
    enum InstallOutcome: Sendable {
        case willRelaunchFromAppBundle(destinationPath: String)
        case openedMountedDMG(mountPath: String)
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let onProgress: @Sendable (Double) -> Void
        var continuation: CheckedContinuation<URL, Error>?

        init(onProgress: @escaping @Sendable (Double) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            let frac = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            onProgress(frac)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = caches.appendingPathComponent("Krama/Updates", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let filename = downloadTask.response?.suggestedFilename ?? "Krama-Update.dmg"
                let dest = dir.appendingPathComponent(filename)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: location, to: dest)
                continuation?.resume(returning: dest)
                continuation = nil
            } catch {
                continuation?.resume(throwing: error)
                continuation = nil
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                continuation?.resume(throwing: error)
                continuation = nil
            }
        }
    }

    static func downloadDMG(from url: URL,
                            onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = DownloadDelegate(onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { cont in
            delegate.continuation = cont
            let task = session.downloadTask(with: url)
            task.resume()
        }
    }

    static func mountDMG(at dmgURL: URL) throws -> URL {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        proc.arguments = ["attach", dmgURL.path, "-nobrowse", "-readonly", "-plist"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "hdiutil failed"
            throw UpdateCheckError("Could not mount disk image: \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        guard let plist = try PropertyListSerialization.propertyList(from: outData, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw UpdateCheckError("Mounted disk image did not report a mount point")
        }
        return URL(fileURLWithPath: mountPoint, isDirectory: true)
    }

    static func install(release: KramaReleaseInfo,
                        onPhase: @escaping @Sendable (String, Double) -> Void) async throws -> InstallOutcome {
        guard let dmgURL = release.dmgDownloadURL else {
            throw UpdateCheckError("This release does not attach a macOS .dmg installer.")
        }
        onPhase("Downloading \(release.dmgFileName ?? "Krama.dmg")…", 0.05)
        let localDMG = try await downloadDMG(from: dmgURL) { frac in
            onPhase("Downloading \(release.dmgFileName ?? "Krama.dmg")…", 0.05 + frac * 0.75)
        }

        onPhase("Mounting disk image…", 0.85)
        let mountURL = try mountDMG(at: localDMG)

        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)) ?? []
        let appInDMG = contents.first(where: { $0.pathExtension == "app" })

        let currentBundleURL = Bundle.main.bundleURL
        let runningFromAppBundle = currentBundleURL.pathExtension == "app"
        let parentDir = currentBundleURL.deletingLastPathComponent()
        let canReplaceInPlace = runningFromAppBundle && fm.isWritableFile(atPath: parentDir.path)

        if canReplaceInPlace, let sourceApp = appInDMG {
            onPhase("Replacing \(currentBundleURL.lastPathComponent) & relaunching…", 0.95)
            let pid = ProcessInfo.processInfo.processIdentifier
            let script = """
            #!/bin/sh
            while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
            BACKUP="\(currentBundleURL.path).bak"
            rm -rf "$BACKUP"
            mv "\(currentBundleURL.path)" "$BACKUP" && ditto "\(sourceApp.path)" "\(currentBundleURL.path)"
            if [ $? -eq 0 ]; then
              rm -rf "$BACKUP"
              /usr/bin/hdiutil detach "\(mountURL.path)" -quiet || true
              open -n "\(currentBundleURL.path)"
            else
              mv "$BACKUP" "\(currentBundleURL.path)" || true
            fi
            """
            let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("krama-update-\(UUID().uuidString).sh")
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher.arguments = [scriptURL.path]
            try launcher.run()
            return .willRelaunchFromAppBundle(destinationPath: currentBundleURL.path)
        }

        onPhase("Opened installer disk image in Finder", 1.0)
        _ = await MainActor.run {
            NSWorkspace.shared.open(mountURL)
        }
        return .openedMountedDMG(mountPath: mountURL.path)
    }
}
