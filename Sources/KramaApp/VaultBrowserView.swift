import AVFoundation
import AppKit
import ImageIO
import KramaCore
import KramaRender
import Metal
import PDFKit
import SwiftUI

@MainActor @Observable
final class VaultModel {
    var assets: [VaultAsset] = []
    var smartFolder: VaultSmartFolder = .all
    var searchText = ""
    var selectedTag: String? = nil
    var colorFilterHex: String? = nil
    var allTags: [String] = []
    var folders: [String] = []
    var totalCount = 0
    var duplicateCount = 0
    var lastIndexMs = 0.0
    var gridMode = true
    var selectedAssetID: String? = nil
    var ui = UIColors(KramaConfig().terminal)
    var statusMessage = ""
    var editingAsset: VaultAsset? = nil

    @ObservationIgnored var onQueryChanged: (() -> Void)?
    @ObservationIgnored var onAddFolder: (() -> Void)?
    @ObservationIgnored var onRemoveFolder: ((String) -> Void)?
    @ObservationIgnored var onReindex: (() -> Void)?
    @ObservationIgnored var onCaptureRegion: (() -> Void)?
    @ObservationIgnored var onOpenAsset: ((VaultAsset) -> Void)?
    @ObservationIgnored var onAddToBoard: ((VaultAsset) -> Void)?
    @ObservationIgnored var onUpdateMetadata: ((String, [String], Double?) -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?
}

@MainActor
final class VaultMediaCache {
    static let shared = VaultMediaCache()
    private var thumbs: [String: NSImage] = [:]
    private var loadingThumbs: Set<String> = []
    private var waveforms: [String: [CGFloat]] = [:]
    private var loadingWaves: Set<String> = []

    func thumbnail(for asset: VaultAsset) -> NSImage? {
        thumbs[asset.path]
    }

    func requestThumbnail(for asset: VaultAsset, completion: @escaping @MainActor (NSImage?) -> Void) {
        if let existing = thumbs[asset.path] {
            completion(existing)
            return
        }
        guard loadingThumbs.insert(asset.path).inserted else { return }
        let path = asset.path
        let kind = asset.kind
        Task.detached(priority: .utility) {
            let cg = Self.renderThumbnailCG(path: path, kind: kind)
            await MainActor.run {
                if let cg {
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    self.thumbs[path] = img
                    completion(img)
                } else {
                    completion(nil)
                }
            }
        }
    }

    func waveform(for path: String) -> [CGFloat]? {
        waveforms[path]
    }

    func requestWaveform(for path: String, completion: @escaping @MainActor ([CGFloat]) -> Void) {
        if let existing = waveforms[path] {
            completion(existing)
            return
        }
        guard loadingWaves.insert(path).inserted else { return }
        Task.detached(priority: .utility) {
            let peaks = Self.computeAudioPeaks(path: path, bins: 24)
            await MainActor.run {
                self.waveforms[path] = peaks
                completion(peaks)
            }
        }
    }

    private nonisolated static func renderThumbnailCG(path: String, kind: VaultAsset.Kind) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        switch kind {
        case .image:
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 220,
                ] as CFDictionary)
            }
            return nil
        case .video:
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 220, height: 150)
            return try? gen.copyCGImage(at: CMTime(seconds: 0.5, preferredTimescale: 600), actualTime: nil)
        case .document:
            if url.pathExtension.lowercased() == "pdf",
               let doc = PDFDocument(url: url),
               let page = doc.page(at: 0) {
                let nsImg = page.thumbnail(of: NSSize(width: 180, height: 220), for: .mediaBox)
                return nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            return nil
        default:
            return nil
        }
    }

    private nonisolated static func computeAudioPeaks(path: String, bins: Int) -> [CGFloat] {
        let fallback: [CGFloat] = (0..<bins).map { i in
            0.25 + 0.55 * abs(CGFloat(sin(Double(i) * 0.65)))
        }
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              file.length > 0 else { return fallback }
        let totalFrames = Int(min(file.length, 44100 * 60))
        let step = max(1, totalFrames / bins)
        let format = file.processingFormat
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(step, 4096))) else {
            return fallback
        }
        var out: [CGFloat] = []
        out.reserveCapacity(bins)
        for b in 0..<bins {
            file.framePosition = AVAudioFramePosition(b * step)
            do {
                try file.read(into: buf, frameCount: min(buf.frameCapacity, AVAudioFrameCount(step)))
            } catch {
                out.append(0.15)
                continue
            }
            let count = Int(buf.frameLength)
            if count == 0 || buf.floatChannelData == nil {
                out.append(0.15)
                continue
            }
            let ptr = buf.floatChannelData![0]
            var peak: Float = 0
            let strideStep = max(1, count / 64)
            for i in stride(from: 0, to: count, by: strideStep) {
                peak = max(peak, abs(ptr[i]))
            }
            out.append(min(1.0, max(0.12, CGFloat(peak) * 1.4)))
        }
        return out
    }
}

/// Renders live mini-previews for visible Vault shader cards (compiled once, paused when off-screen).
@MainActor @Observable
final class VaultShaderPreviewCache {
    static let shared = VaultShaderPreviewCache()
    private var context: RenderContext?
    private var nodes: [String: ShaderNode] = [:]
    private var failedPaths: Set<String> = []
    private var frames: [String: NSImage] = [:]
    private var visibleRefCounts: [String: Int] = [:]
    private var tickTimer: Timer?

    func image(for path: String) -> NSImage? {
        frames[path]
    }

    func markVisible(_ path: String, active: Bool) {
        if active {
            visibleRefCounts[path, default: 0] += 1
            ensureCompiled(path)
        } else {
            let next = (visibleRefCounts[path] ?? 0) - 1
            if next <= 0 {
                visibleRefCounts.removeValue(forKey: path)
            } else {
                visibleRefCounts[path] = next
            }
        }
        syncTimer()
    }

    private func ensureCompiled(_ path: String) {
        guard nodes[path] == nil, !failedPaths.contains(path) else { return }
        if context == nil {
            context = try? RenderContext()
        }
        guard let context else { return }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard ["metal", "glsl", "fs"].contains(ext) else {
            failedPaths.insert(path)
            return
        }
        if nodes.count >= 16, let evictKey = nodes.keys.first(where: { visibleRefCounts[$0] == nil }) ?? nodes.keys.first {
            nodes.removeValue(forKey: evictKey)
        }
        let url = URL(fileURLWithPath: path)
        if let shader = try? ShaderNode(id: NodeID(), url: url, context: context) {
            shader.setPixelSize(width: 112, height: 72)
            nodes[path] = shader
        } else {
            failedPaths.insert(path)
        }
    }

    private func syncTimer() {
        let shouldRun = !visibleRefCounts.isEmpty
        if shouldRun && tickTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.renderVisibleTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        } else if !shouldRun {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }

    private func renderVisibleTick() {
        guard let context, !visibleRefCounts.isEmpty,
              let cb = context.queue.makeCommandBuffer() else { return }
        var rendered: [(String, ShaderNode)] = []
        for path in visibleRefCounts.keys {
            guard let node = nodes[path] else { continue }
            node.render(cb)
            rendered.append((path, node))
        }
        guard !rendered.isEmpty else { return }
        cb.commit()
        cb.waitUntilCompleted()
        for (path, node) in rendered {
            if let tex = node.outputTexture, let img = textureThumbnailImage(tex, maxWidth: 112) {
                frames[path] = img
            }
        }
    }
}

struct VaultBrowserView: View {
    @Bindable var model: VaultModel
    private var ui: UIColors { model.ui }

    @State private var tagsDraft = ""
    @State private var bpmDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            headerControls
            smartFolderBar
            if !model.allTags.isEmpty || model.colorFilterHex != nil {
                tagAndColorBar
            }
            Rectangle().fill(ui.line).frame(height: 1)
            assetListOrGrid
            Rectangle().fill(ui.line).frame(height: 1)
            footerStatusBar
        }
        .background(ui.panel)
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
        .sheet(item: $model.editingAsset) { asset in
            editMetadataSheet(for: asset)
        }
    }

    private var headerControls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(ui.dim)
                    TextField("Search name, #tag, bpm:128, color:#FF5500", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ui.text)
                        .onChange(of: model.searchText) { _, _ in model.onQueryChanged?() }
                    if !model.searchText.isEmpty {
                        Button {
                            model.searchText = ""
                            model.onQueryChanged?()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(ui.dim)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search query")
                    }
                }
                .padding(.horizontal, 7).padding(.vertical, 5)
                .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))

                Button { model.gridMode.toggle() } label: {
                    Image(systemName: model.gridMode ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 11.5))
                        .foregroundStyle(ui.dim)
                        .frame(width: 24, height: 24)
                        .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Toggle Vault Grid / List")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    vaultActionPill("+ Folder", icon: "folder.badge.plus", help: "Add a folder to the Vault index") {
                        model.onAddFolder?()
                    }
                    vaultActionPill("Capture", icon: "camera.viewfinder", help: "Capture a screen region straight to Vault") {
                        model.onCaptureRegion?()
                    }
                    vaultActionPill("Reindex", icon: "arrow.clockwise", help: "Rescan Vault folders & captures") {
                        model.onReindex?()
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 6)
    }

    private var smartFolderBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(VaultSmartFolder.allCases, id: \.self) { folder in
                    let active = (model.smartFolder == folder)
                    Button {
                        model.smartFolder = folder
                        model.onQueryChanged?()
                    } label: {
                        Text(folder.title.uppercased())
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(active ? ui.accent : ui.dim)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(active ? ui.accent.opacity(0.16) : ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(active ? ui.accent : ui.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Filter Vault to \(folder.title)")
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
    }

    private var tagAndColorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if let hex = model.colorFilterHex, let rgb = KramaCore.RGBColor(hex: hex) {
                    Button {
                        model.colorFilterHex = nil
                        model.onQueryChanged?()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b))
                                .frame(width: 9, height: 9)
                            Text(hex)
                                .font(.system(size: 9, design: .monospaced))
                            Image(systemName: "xmark")
                                .font(.system(size: 8))
                        }
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(ui.raised, in: Capsule())
                        .overlay(Capsule().stroke(ui.accent, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Clear colour filter \(hex)")
                }
                ForEach(model.allTags, id: \.self) { tag in
                    let active = (model.selectedTag == tag)
                    Button {
                        model.selectedTag = active ? nil : tag
                        model.onQueryChanged?()
                    } label: {
                        Text("#\(tag)")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(active ? ui.accent : ui.dim)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(active ? ui.accent.opacity(0.16) : ui.control, in: Capsule())
                            .overlay(Capsule().stroke(active ? ui.accent : ui.line, lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                    .help("Filter Vault by tag #\(tag)")
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private var assetListOrGrid: some View {
        if model.assets.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: model.folders.isEmpty ? "folder.badge.questionmark" : "tray")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(ui.dim)
                Text(model.folders.isEmpty ? "No Vault Folders Yet" : "No Matching Assets")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ui.text)
                Text(model.folders.isEmpty
                     ? "Add a folder (shaders, loops, textures, studios) or Capture a screen region."
                     : "Try another search query, #tag, or Smart Folder.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(ui.dim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                if model.folders.isEmpty {
                    Button("Add Folder…") { model.onAddFolder?() }
                        .font(.system(size: 11, weight: .medium))
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.gridMode {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 118, maximum: 150), spacing: 8)], spacing: 8) {
                    ForEach(model.assets) { asset in
                        VaultGridCard(
                            asset: asset,
                            selected: model.selectedAssetID == asset.id,
                            ui: ui,
                            onSelect: { model.selectedAssetID = asset.id },
                            onOpen: { model.onOpenAsset?(asset) },
                            onFilterColor: { hex in
                                model.colorFilterHex = hex
                                model.onQueryChanged?()
                            }
                        )
                        .onDrag {
                            dragItemProvider(for: asset)
                        }
                        .contextMenu { assetContextMenu(asset) }
                    }
                }
                .padding(8)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.assets) { asset in
                        VaultListRow(
                            asset: asset,
                            selected: model.selectedAssetID == asset.id,
                            ui: ui,
                            onSelect: { model.selectedAssetID = asset.id },
                            onOpen: { model.onOpenAsset?(asset) }
                        )
                        .onDrag {
                            dragItemProvider(for: asset)
                        }
                        .contextMenu { assetContextMenu(asset) }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func dragItemProvider(for asset: VaultAsset) -> NSItemProvider {
        let url = URL(fileURLWithPath: asset.path)
        return NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL)
    }

    @ViewBuilder
    private func assetContextMenu(_ asset: VaultAsset) -> some View {
        Button("Open in Canvas") { model.onOpenAsset?(asset) }
        Button("Add to Moodboard") { model.onAddToBoard?(asset) }
        Divider()
        Button("Edit Tags & BPM…") {
            tagsDraft = asset.tags.joined(separator: ", ")
            bpmDraft = asset.bpm.map { String(Int(clampingRounded: $0, to: 1...999)) } ?? ""
            model.editingAsset = asset
        }
        if let firstHex = asset.palette.first {
            Button("Find Similar Colors (\(firstHex))") {
                model.colorFilterHex = firstHex
                model.onQueryChanged?()
            }
        }
        Divider()
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(asset.path, forType: .string)
        }
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: asset.path)])
        }
    }

    private var footerStatusBar: some View {
        HStack(spacing: 6) {
            Text("\(model.assets.count)/\(model.totalCount) assets")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(ui.dim)
            if model.duplicateCount > 0 {
                Text("· \(model.duplicateCount) dupes")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.statusWarning)
            }
            Spacer()
            Text(String(format: "%.0f ms", model.lastIndexMs))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(ui.faint)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(ui.chassis)
    }

    private func editMetadataSheet(for asset: VaultAsset) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Metadata — \(asset.fileName)")
                .font(.system(size: 13, weight: .semibold))
            TextField("Tags (comma-separated)", text: $tagsDraft)
                .textFieldStyle(.roundedBorder)
            TextField("BPM (e.g. 128)", text: $bpmDraft)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { model.editingAsset = nil }
                Button("Save") {
                    let tags = tagsDraft.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                    let bpm = Double(bpmDraft.trimmingCharacters(in: .whitespaces))
                    model.onUpdateMetadata?(asset.id, tags, bpm)
                    model.editingAsset = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func vaultActionPill(_ title: String, icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CompactLabel(title: title, systemImage: icon, iconFont: .system(size: 10, weight: .medium))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(ui.text)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, ui.compactMode ? 6 : 7).padding(.vertical, 3.5)
                .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct VaultGridCard: View {
    let asset: VaultAsset
    let selected: Bool
    let ui: UIColors
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onFilterColor: (String) -> Void

    @State private var thumb: NSImage? = nil
    @State private var peaks: [CGFloat] = []
    private let shaderCache = VaultShaderPreviewCache.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottomLeading) {
                previewArea
                    .frame(height: 70)
                    .frame(maxWidth: .infinity)
                    .background(ui.chassis)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                if !asset.palette.isEmpty {
                    HStack(spacing: 2) {
                        ForEach(asset.palette.prefix(4), id: \.self) { hex in
                            if let rgb = KramaCore.RGBColor(hex: hex) {
                                Button { onFilterColor(hex) } label: {
                                    Circle()
                                        .fill(Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b))
                                        .frame(width: 8, height: 8)
                                        .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 0.5))
                                }
                                .buttonStyle(.plain)
                                .help("Filter by \(hex)")
                            }
                        }
                    }
                    .padding(3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(4)
                }
            }

            HStack(spacing: 4) {
                Text(asset.fileName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(selected ? ui.accent : ui.text)
                    .lineLimit(1)
                Spacer()
                if let bpm = asset.bpm, bpm.isFinite {
                    Text("\(Int(clampingRounded: bpm, to: 1...999))")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ui.accent)
                }
            }

            HStack(spacing: 4) {
                Text(asset.kind.rawValue.uppercased())
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(kindColor(asset.kind, ui: ui))
                if let tag = asset.tags.first {
                    Text("#\(tag)")
                        .font(.system(size: 8.5))
                        .foregroundStyle(ui.dim)
                        .lineLimit(1)
                }
            }
        }
        .padding(5)
        .background(selected ? ui.raised : ui.panel)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? ui.accent : ui.line, lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onOpen() }
        .onTapGesture(count: 1) { onSelect() }
        .onAppear {
            if asset.kind == .shader {
                shaderCache.markVisible(asset.path, active: true)
            } else if asset.kind == .audio {
                VaultMediaCache.shared.requestWaveform(for: asset.path) { peaks = $0 }
            } else {
                VaultMediaCache.shared.requestThumbnail(for: asset) { thumb = $0 }
            }
        }
        .onDisappear {
            if asset.kind == .shader {
                shaderCache.markVisible(asset.path, active: false)
            }
        }
    }

    @ViewBuilder
    private var previewArea: some View {
        if asset.kind == .shader {
            if let liveImg = shaderCache.image(for: asset.path) {
                Image(nsImage: liveImg)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 20))
                    .foregroundStyle(ui.catShader)
            }
        } else if asset.kind == .audio {
            HStack(alignment: .center, spacing: 2) {
                let bars = peaks.isEmpty ? Array(repeating: CGFloat(0.35), count: 16) : Array(peaks.prefix(20))
                ForEach(bars.indices, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(ui.catAudio)
                        .frame(width: 3, height: max(4, bars[idx] * 48))
                }
            }
            .padding(.horizontal, 6)
        } else if let thumb {
            Image(nsImage: thumb)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            Image(systemName: kindIcon(asset.kind))
                .font(.system(size: 20))
                .foregroundStyle(kindColor(asset.kind, ui: ui))
                .help("\(asset.kind.rawValue.capitalized) asset")
        }
    }
}

private struct VaultListRow: View {
    let asset: VaultAsset
    let selected: Bool
    let ui: UIColors
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(kindColor(asset.kind, ui: ui))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(asset.fileName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? ui.accent : ui.text)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(asset.kind.rawValue.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ui.dim)
                    if let bpm = asset.bpm, bpm.isFinite {
                        Text("\(Int(clampingRounded: bpm, to: 1...999)) bpm")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(ui.accent)
                    }
                    if !asset.tags.isEmpty {
                        Text(asset.tags.map { "#\($0)" }.joined(separator: " "))
                            .font(.system(size: 9))
                            .foregroundStyle(ui.dim)
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(selected ? ui.raised : .clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onOpen() }
        .onTapGesture(count: 1) { onSelect() }
    }
}

private func kindColor(_ kind: VaultAsset.Kind, ui: UIColors) -> Color {
    switch kind {
    case .shader: ui.catShader
    case .image: ui.catImage
    case .video: ui.catVideo
    case .audio: ui.catAudio
    case .document: ui.catDocument
    case .lut: ui.secondaryAccent
    case .model: ui.catLiveIO
    case .workspace: ui.accent
    case .other: ui.dim
    }
}

private func kindIcon(_ kind: VaultAsset.Kind) -> String {
    switch kind {
    case .shader: "sparkles.rectangle.stack"
    case .image: "photo"
    case .video: "film"
    case .audio: "waveform"
    case .document: "doc.text"
    case .lut: "camera.filters"
    case .model: "cube"
    case .workspace: "rectangle.3.group.bubble.left"
    case .other: "doc"
    }
}
