import AVFoundation
import AppKit
import KramaCore
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private func swiftColor(_ rgb: KramaCore.RGBColor) -> Color {
    Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
}

private func swiftColor(hex: String?, fallback: Color = .white) -> Color {
    guard let hex, let rgb = KramaCore.RGBColor(hex: hex) else { return fallback }
    return swiftColor(rgb)
}

/// Hosting view for the Moodboard lens so hidden/fading state never intercepts `CanvasView` clicks
/// (`close`/`minimize`/`solo`/divider resize/terminal) and Backspace/Delete removes selected cards.
@MainActor
final class MoodboardHostingView: NSHostingView<MoodboardView> {
    private let moodboardModel: MoodboardModel

    init(model: MoodboardModel, isFloatingHost: Bool = false) {
        self.moodboardModel = model
        super.init(rootView: MoodboardView(model: model, isFloatingHost: isFloatingHost))
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    @available(*, unavailable) required init(rootView: MoodboardView) { fatalError("not used") }

    override var acceptsFirstResponder: Bool {
        !isHidden && !isHiddenOrHasHiddenAncestor && alphaValue > 0.05 && bounds.width > 0 && bounds.height > 0
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, alphaValue > 0.05, bounds.width > 0, bounds.height > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func scrollWheel(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let topY = isFlipped ? local.y : (bounds.height - local.y)
        if topY < 48 {
            super.scrollWheel(with: event)
            return
        }
        if let hit = super.hitTest(local), (hit is NSTextView || hit.enclosingScrollView != nil) {
            super.scrollWheel(with: event)
            return
        }
        guard let next = CanvasZoomMath.cursorAnchoredScrollZoom(
            currentZoom: moodboardModel.state.zoom,
            currentPan: Point2D(x: moodboardModel.state.panX, y: moodboardModel.state.panY),
            cursorInCanvas: Point2D(x: Double(local.x), y: Double(topY)),
            scrollingDeltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            minZoom: 0.25,
            maxZoom: 3.0
        ) else { return }
        moodboardModel.onPanZoomChanged?(next.pan.x, next.pan.y, next.zoom)
    }

    override func keyDown(with event: NSEvent) {
        let isEditingText = (window?.firstResponder is NSTextView)
        if !isEditingText && (event.keyCode == 51 || event.keyCode == 117), moodboardModel.deleteSelection() {
            return
        }
        super.keyDown(with: event)
    }
}

/// Container view for the popped-out Floating Moodboard window that keeps content below
/// macOS's titlebar when bordered and edge-to-edge when borderless without mutating `styleMask`.
@MainActor
final class FloatingBoardContainerView: NSView {
    let host: MoodboardHostingView
    var borderlessChrome = false {
        didSet {
            guard borderlessChrome != oldValue else { return }
            needsLayout = true
        }
    }

    init(model: MoodboardModel) {
        self.host = MoodboardHostingView(model: model, isFloatingHost: true)
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(host)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let titlebarInset: CGFloat = (!borderlessChrome && window != nil)
            ? max(0, bounds.height - window!.contentLayoutRect.height)
            : 0
        host.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - titlebarInset))
    }
}

@MainActor @Observable
final class MoodboardModel {
    var state = MoodboardState()
    var selectedIDs: Set<String> = []
    var selectedConnectorID: String? = nil
    var ui = UIColors(KramaConfig().terminal)
    var canApplyColorToNode = false
    var focusedNodeName = ""
    var isPoppedOut = false
    var alwaysOnTop = true
    var borderless = false

    @ObservationIgnored var onAddMedia: (([String], CGPoint?) -> Void)?
    @ObservationIgnored var onAddSwatch: ((String, String) -> Void)?
    @ObservationIgnored var onAddNote: ((String, String) -> Void)?
    @ObservationIgnored var onUpdateNote: ((String, String, String) -> Void)?
    @ObservationIgnored var onMoveItem: ((String, Double, Double) -> Void)?
    @ObservationIgnored var onResizeItem: ((String, Double, Double) -> Void)?
    @ObservationIgnored var onGroupSelected: ((String, [String]) -> Void)?
    @ObservationIgnored var onUngroup: ((String) -> Void)?
    @ObservationIgnored var onConnectItems: ((String, String, String?) -> Void)?
    @ObservationIgnored var onDisconnectConnector: ((String) -> Void)?
    @ObservationIgnored var onSampleColors: ((String, Bool) -> Void)?
    @ObservationIgnored var onSendPaletteToRamp: (([String]) -> Void)?
    @ObservationIgnored var onAutoArrange: (() -> Void)?
    @ObservationIgnored var onRemoveSelected: (([String]) -> Void)?
    @ObservationIgnored var onClear: (() -> Void)?
    @ObservationIgnored var onOpenMediaInCanvas: ((String) -> Void)?
    @ObservationIgnored var onApplyColorToSelectedNode: ((String) -> Void)?
    @ObservationIgnored var onPanZoomChanged: ((Double, Double, Double) -> Void)?
    @ObservationIgnored var onTogglePopOut: (() -> Void)?
    @ObservationIgnored var onBringFloatingToFront: (() -> Void)?
    @ObservationIgnored var onToggleAlwaysOnTop: (() -> Void)?
    @ObservationIgnored var onToggleBorderless: (() -> Void)?
    @ObservationIgnored var onFocusBoard: (() -> Void)?

    @discardableResult
    func deleteSelection() -> Bool {
        if !selectedIDs.isEmpty {
            onRemoveSelected?(Array(selectedIDs))
            selectedIDs.removeAll()
            return true
        }
        if let connID = selectedConnectorID {
            onDisconnectConnector?(connID)
            selectedConnectorID = nil
            return true
        }
        return false
    }
}

@MainActor
private final class BoardThumbCache {
    static let shared = BoardThumbCache()
    private var cache: [String: NSImage] = [:]
    private var excerptCache: [String: String] = [:]

    func image(for path: String, isVideo: Bool) -> NSImage? {
        if let existing = cache[path] { return existing }
        let url = URL(fileURLWithPath: path)
        if isVideo {
            let asset = AVAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 480, height: 320)
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                cache[path] = img
                return img
            }
            return nil
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        cache[path] = img
        return img
    }

    func pdfThumbnail(for path: String) -> NSImage? {
        let key = "pdf::\(path)"
        if let existing = cache[key] { return existing }
        let url = URL(fileURLWithPath: path)
        guard let doc = PDFDocument(url: url), let page = doc.page(at: 0) else { return nil }
        let img = page.thumbnail(of: NSSize(width: 420, height: 540), for: .mediaBox)
        cache[key] = img
        return img
    }

    func excerpt(for path: String, maxLines: Int = 12) -> String? {
        if let existing = excerptCache[path] { return existing }
        guard let handle = FileHandle(forReadingAtPath: path),
              let data = try? handle.read(upToCount: 4096) else { return nil }
        try? handle.close()
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let lines = raw.components(separatedBy: .newlines).prefix(maxLines)
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        excerptCache[path] = joined
        return joined
    }
}

@MainActor
private final class BoardOpenPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    static let shared = BoardOpenPanelDelegate()
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if url.hasDirectoryPath { return true }
        return MoodboardState.supportedFileExtensions.contains(url.pathExtension.lowercased())
    }
}

struct MoodboardView: View {
    @Bindable var model: MoodboardModel
    var isFloatingHost = false
    private var ui: UIColors { model.ui }

    @State private var swatchColor = Color(.sRGB, red: 1.0, green: 0.42, blue: 0.21)
    @State private var showGroupPrompt = false
    @State private var groupNameDraft = "Mood Group"
    @State private var panBase: CGPoint? = nil
    @State private var zoomBase: Double? = nil
    @State private var marqueeStart: CGPoint? = nil
    @State private var marqueeCurrent: CGPoint? = nil
    @State private var marqueeBaseSelection: Set<String> = []
    @State private var dragStartPositions: [String: Point2D] = [:]
    @State private var statusMessage: String? = nil
    @State private var boxSelectMode = false
    @State private var connectMode = false
    @State private var connectSourceID: String? = nil

    private var selectedItems: [MoodboardItem] {
        model.state.items.filter { model.selectedIDs.contains($0.id) }
    }

    private var selectedPaletteColors: [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in selectedItems {
            let candidates = !item.palette.isEmpty ? item.palette : (item.colorHex.map { [$0] } ?? [])
            for hex in candidates {
                let norm = hex.uppercased()
                if seen.insert(norm).inserted { out.append(norm) }
            }
        }
        return out
    }

    var body: some View {
        Group {
            if !isFloatingHost && model.isPoppedOut {
                poppedOutPlaceholder
            } else {
                ZStack(alignment: .top) {
                    boardCanvas
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers, location in
                            handleDrop(providers: providers, at: location)
                        }

                    VStack(spacing: 6) {
                        topBar
                        if showGroupPrompt {
                            groupPromptBar
                        }
                        if let msg = statusMessage {
                            Text(msg)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(ui.accent)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(ui.panel.opacity(0.94), in: Capsule())
                                .overlay(Capsule().stroke(ui.line, lineWidth: 1))
                        }
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ui.chassis)
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }

    private var poppedOutPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "pip")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(ui.accent)
            Text("Moodboard is floating in its own window")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ui.text)
            Text("Switch to Work (⌘1) or Patchbay (⌘2) while keeping your references visible above.")
                .font(.system(size: 11))
                .foregroundStyle(ui.dim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 8) {
                boardPill("Bring to Front", icon: "macwindow.on.rectangle", tint: ui.accent,
                          help: "Focus the Floating Moodboard window") {
                    model.onBringFloatingToFront?()
                }
                boardPill("Dock Back Here", icon: "pip.exit",
                          help: "Close the floating window and dock Moodboard back into this lens") {
                    model.onTogglePopOut?()
                }
            }
        }
    }

    private var boardCanvas: some View {
        let zoom = model.state.zoom
        let panX = model.state.panX
        let panY = model.state.panY

        return GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                // Subtle dot-grid background
                Canvas { ctx, size in
                    let step = max(12.0, 28.0 * zoom)
                    let ox = panX.truncatingRemainder(dividingBy: step)
                    let oy = panY.truncatingRemainder(dividingBy: step)
                    ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ui.chassis))
                    var y = oy
                    while y < size.height {
                        var x = ox
                        while x < size.width {
                            ctx.fill(Path(CGRect(x: x, y: y, width: 1.5, height: 1.5)), with: .color(ui.line.opacity(0.55)))
                            x += step
                        }
                        y += step
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    model.selectedIDs.removeAll()
                    statusMessage = nil
                    model.onFocusBoard?()
                }
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named("boardSpace"))
                        .onChanged { drag in
                            if marqueeStart == nil && panBase == nil {
                                let wantsMarquee = boxSelectMode
                                    || NSEvent.modifierFlags.contains(.command)
                                    || NSEvent.modifierFlags.contains(.shift)
                                if wantsMarquee {
                                    let additive = NSEvent.modifierFlags.contains(.shift)
                                    marqueeBaseSelection = additive ? model.selectedIDs : []
                                    updateMarquee(start: drag.startLocation, current: drag.location, panX: panX, panY: panY, zoom: zoom)
                                    return
                                }
                                panBase = CGPoint(x: panX, y: panY)
                            }
                            if let start = marqueeStart {
                                updateMarquee(start: start, current: drag.location, panX: panX, panY: panY, zoom: zoom)
                            } else if let base = panBase {
                                model.onPanZoomChanged?(base.x + drag.translation.width, base.y + drag.translation.height, zoom)
                            }
                        }
                        .onEnded { _ in
                            marqueeStart = nil
                            marqueeCurrent = nil
                            marqueeBaseSelection.removeAll()
                            panBase = nil
                        }
                )

                // Empty board onboarding hint
                if model.state.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "rectangle.3.group")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(ui.dim)
                        Text("Moodboard")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ui.text)
                        Text("Drop images, clips, shaders, PDFs, Markdown, or text files here.\nLeft-click drag to pan, ⌘+drag (or Box Select) to multi-select, scroll to zoom.")
                            .font(.system(size: 11))
                            .foregroundStyle(ui.dim)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 400)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .allowsHitTesting(false)
                }

                // Group backdrops
                ForEach(model.state.groups) { group in
                    let c = swiftColor(hex: group.colorHex, fallback: ui.accent)
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(c.opacity(0.08))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(c.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
                        Text(group.name.uppercased())
                            .font(.system(size: 9.5, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(c)
                            .padding(.horizontal, 10).padding(.top, 8)
                    }
                    .frame(width: group.width * zoom, height: group.height * zoom)
                    .offset(x: group.x * zoom + panX, y: group.y * zoom + panY)
                    .allowsHitTesting(false)
                }

                // Bezier arrows & connectors
                BoardConnectorLayer(
                    items: model.state.items,
                    connectors: model.state.connectors,
                    selectedConnectorID: model.selectedConnectorID,
                    panX: panX,
                    panY: panY,
                    zoom: zoom,
                    ui: ui,
                    onSelectConnector: { id in
                        model.selectedIDs.removeAll()
                        model.selectedConnectorID = id
                        model.onFocusBoard?()
                    }
                )

                // Board items
                ForEach(model.state.items) { item in
                    let isSel = model.selectedIDs.contains(item.id)
                    MoodboardCardView(
                        item: item,
                        selected: isSel || connectSourceID == item.id,
                        zoom: zoom,
                        ui: ui,
                        onSelect: { append in
                            model.selectedConnectorID = nil
                            if connectMode {
                                if let src = connectSourceID, src != item.id {
                                    model.onConnectItems?(src, item.id, nil)
                                    connectSourceID = nil
                                    connectMode = false
                                    statusMessage = "Connected cards"
                                } else {
                                    connectSourceID = item.id
                                    statusMessage = "Click target card to finish arrow…"
                                }
                                model.onFocusBoard?()
                                return
                            }
                            if append {
                                if isSel { model.selectedIDs.remove(item.id) } else { model.selectedIDs.insert(item.id) }
                            } else {
                                model.selectedIDs = [item.id]
                            }
                            if item.kind != .note { model.onFocusBoard?() }
                        },
                        onEditNote: { title, text in
                            model.onUpdateNote?(item.id, title, text)
                        },
                        onResize: { newW, newH in
                            model.onResizeItem?(item.id, newW, newH)
                        },
                        onTapColor: { hex in
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(hex, forType: .string)
                            if model.canApplyColorToNode {
                                model.onApplyColorToSelectedNode?(hex)
                                statusMessage = "Applied \(hex) to \(model.focusedNodeName)"
                            } else {
                                statusMessage = "Copied \(hex)"
                            }
                        }
                    )
                    .frame(width: item.width * zoom, height: item.height * zoom)
                    .offset(x: item.x * zoom + panX, y: item.y * zoom + panY)
                    .gesture(
                        DragGesture(minimumDistance: 5, coordinateSpace: .named("boardSpace"))
                            .onChanged { drag in
                                if !model.selectedIDs.contains(item.id) {
                                    model.selectedIDs = [item.id]
                                }
                                if dragStartPositions.isEmpty {
                                    for id in model.selectedIDs {
                                        if let match = model.state.items.first(where: { $0.id == id }) {
                                            dragStartPositions[id] = Point2D(x: match.x, y: match.y)
                                        }
                                    }
                                }
                                let dx = Double(drag.translation.width) / max(zoom, 0.25)
                                let dy = Double(drag.translation.height) / max(zoom, 0.25)
                                for (id, origin) in dragStartPositions {
                                    model.onMoveItem?(id, origin.x + dx, origin.y + dy)
                                }
                            }
                            .onEnded { _ in dragStartPositions.removeAll() }
                    )
                }

                // Marquee selection box
                if let start = marqueeStart, let current = marqueeCurrent {
                    let rect = normalizedRect(from: start, to: current)
                    Rectangle()
                        .fill(ui.accent.opacity(0.14))
                        .overlay(Rectangle().stroke(ui.accent.opacity(0.9), lineWidth: 1.25))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                        .zIndex(40)
                }
            }
            .coordinateSpace(name: "boardSpace")
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { val in
                        if zoomBase == nil { zoomBase = zoom }
                        let next = (zoomBase ?? zoom) * Double(val.magnification)
                        model.onPanZoomChanged?(panX, panY, min(max(next, 0.25), 3.0))
                    }
                    .onEnded { _ in zoomBase = nil }
            )
        }
    }

    private func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func updateMarquee(start: CGPoint, current: CGPoint, panX: Double, panY: Double, zoom: Double) {
        marqueeStart = start
        marqueeCurrent = current
        let rect = normalizedRect(from: start, to: current)
        var selected = marqueeBaseSelection
        for item in model.state.items {
            let itemRect = CGRect(
                x: item.x * zoom + panX,
                y: item.y * zoom + panY,
                width: item.width * zoom,
                height: item.height * zoom
            )
            if itemRect.intersects(rect) {
                selected.insert(item.id)
            }
        }
        model.selectedIDs = selected
        model.onFocusBoard?()
    }

    private var topBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if isFloatingHost {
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
                    .help("Drag to move floating board window")
                }
                boardPill("+ Files", icon: "doc.badge.plus", help: "Add images, clips, shaders, PDFs, Markdown, or text files") { pickMedia() }
                HStack(spacing: 4) {
                    ColorPicker("", selection: $swatchColor, supportsOpacity: false).labelsHidden()
                    boardPill("+ Swatch", icon: "swatchpalette", help: "Add a colour swatch card") {
                        let ns = NSColor(swatchColor).usingColorSpace(.sRGB) ?? .white
                        let hex = KramaCore.RGBColor(r: ns.redComponent, g: ns.greenComponent, b: ns.blueComponent).hex
                        model.onAddSwatch?(hex, hex)
                    }
                }
                boardPill("+ Note", icon: "note.text", help: "Add a sticky note") {
                    model.onAddNote?("Note", "Write visual direction, shaders, or prompts here…")
                }
                boardPill("Eyedropper", icon: "eyedropper.halffull",
                          help: "Sample any pixel on the board or macOS screen and pin as a live colour swatch") {
                    pickScreenPixelColor()
                }

                Rectangle().fill(ui.line).frame(width: 1, height: 14)

                boardPill("Sample Colors", icon: "eyedropper",
                          disabled: selectedItems.first(where: { $0.kind == .image }) == nil,
                          help: "Sample dominant colours from selected image and create swatches") {
                    if let firstImg = selectedItems.first(where: { $0.kind == .image }) {
                        model.onSampleColors?(firstImg.id, true)
                    }
                }
                if !selectedPaletteColors.isEmpty {
                    boardPill("To Ramp", icon: "slider.horizontal.3",
                              tint: ui.catShader,
                              help: "Convert selected palette/swatches into Ramp node gradient stops") {
                        model.onSendPaletteToRamp?(selectedPaletteColors)
                    }
                }

                boardPill(connectMode ? "Connecting…" : "Connect", icon: "arrow.triangle.branch",
                          tint: connectMode ? ui.accent : nil,
                          help: selectedItems.count >= 2
                              ? "Connect selected cards with Bezier arrows"
                              : "Click two cards to draw a Bezier connector arrow") {
                    if selectedItems.count >= 2 {
                        for i in 0..<(selectedItems.count - 1) {
                            model.onConnectItems?(selectedItems[i].id, selectedItems[i + 1].id, nil)
                        }
                        connectMode = false
                        connectSourceID = nil
                        statusMessage = "Connected \(selectedItems.count) cards"
                    } else {
                        connectMode.toggle()
                        connectSourceID = selectedItems.first?.id
                        statusMessage = connectMode
                            ? (connectSourceID == nil ? "Click source card, then target card" : "Click target card to finish arrow…")
                            : nil
                    }
                }

                boardPill("Group", icon: "rectangle.3.group",
                          disabled: selectedItems.isEmpty,
                          help: "Group selected board cards") {
                    groupNameDraft = "Group \(model.state.groups.count + 1)"
                    showGroupPrompt.toggle()
                }
                boardPill("Ungroup", icon: "rectangle.split.2x1",
                          disabled: selectedItems.allSatisfy { $0.groupName == nil },
                          help: "Remove selected cards from their group") {
                    for g in Set(selectedItems.compactMap(\.groupName)) {
                        model.onUngroup?(g)
                    }
                }
                boardPill("Auto Arrange", icon: "square.grid.2x2",
                          disabled: model.state.items.isEmpty,
                          help: "Tidy groups & cards into a clean grid") {
                    model.onAutoArrange?()
                }
                boardPill("Box Select", icon: "selection.pin.in.out",
                          tint: boxSelectMode ? ui.accent : nil,
                          help: "Toggle left-drag marquee box selection (or hold ⌘+drag)") {
                    boxSelectMode.toggle()
                }

                if let firstMedia = selectedItems.first(where: { $0.filePath != nil }) {
                    Rectangle().fill(ui.line).frame(width: 1, height: 14)
                    boardPill("Open in Canvas", icon: "arrow.up.right.square",
                              tint: ui.catLiveIO,
                              help: "Open selected file as a live Krama node") {
                        if let path = firstMedia.filePath {
                            model.onOpenMediaInCanvas?(path)
                        }
                    }
                }

                if let firstColorHex = selectedItems.first?.colorHex, model.canApplyColorToNode {
                    boardPill("Apply to \(model.focusedNodeName)", icon: "paintpalette",
                              tint: ui.accent,
                              help: "Apply colour to selected node's tint or Ramp start") {
                        model.onApplyColorToSelectedNode?(firstColorHex)
                    }
                }

                if !model.selectedIDs.isEmpty || model.selectedConnectorID != nil {
                    boardPill("Delete", icon: "trash",
                              help: "Remove selected Moodboard cards or connector") {
                        _ = model.deleteSelection()
                    }
                }

                Rectangle().fill(ui.line).frame(width: 1, height: 14)

                HStack(spacing: 4) {
                    Button {
                        model.onPanZoomChanged?(model.state.panX, model.state.panY, max(0.25, model.state.zoom - 0.1))
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .help("Zoom out Moodboard")
                    Text("\(Int(model.state.zoom * 100))%")
                        .font(.system(size: 10)).monospacedDigit().foregroundStyle(ui.dim).frame(width: 34)
                    Button {
                        model.onPanZoomChanged?(model.state.panX, model.state.panY, min(3.0, model.state.zoom + 0.1))
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .help("Zoom in Moodboard")
                    Button {
                        model.onPanZoomChanged?(0, 0, 1.0)
                    } label: {
                        Text("Reset").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                    }
                    .help("Reset Moodboard pan & zoom to 100%")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(ui.panel.opacity(0.95), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(ui.line, lineWidth: 1))
        }
    }

    private var groupPromptBar: some View {
        HStack(spacing: 6) {
            Text("Group name:")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ui.dim)
            TextField("", text: $groupNameDraft)
                .font(.system(size: 11))
                .textFieldStyle(.plain)
                .frame(width: 150)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            Button("Create") {
                model.onGroupSelected?(groupNameDraft, Array(model.selectedIDs))
                showGroupPrompt = false
            }
            .font(.system(size: 10.5, weight: .semibold))
            Button("Cancel") { showGroupPrompt = false }
                .font(.system(size: 10.5))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(ui.panel.opacity(0.95), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.line, lineWidth: 1))
    }

    private func boardPill(_ title: String, icon: String, tint: Color? = nil, disabled: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CompactLabel(title: title, systemImage: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(disabled ? ui.faint : (tint ?? ui.text))
                .padding(.horizontal, ui.compactMode ? 6 : 8).padding(.vertical, 4)
                .background(ui.control, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke((tint ?? ui.line).opacity(disabled ? 0.35 : 0.7), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func pickScreenPixelColor() {
        NSColorSampler().show { color in
            guard let picked = color?.usingColorSpace(.sRGB) else { return }
            let hex = KramaCore.RGBColor(
                r: picked.redComponent,
                g: picked.greenComponent,
                b: picked.blueComponent
            ).hex
            Task { @MainActor in
                model.onAddSwatch?(hex, hex)
                statusMessage = "Pinned eyedropper swatch \(hex)"
            }
        }
    }

    private func pickMedia() {
        let panel = NSOpenPanel()
        panel.title = "Add Files to Moodboard"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.delegate = BoardOpenPanelDelegate.shared
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        model.onAddMedia?(panel.urls.map(\.path), nil)
    }

    private func handleDrop(providers: [NSItemProvider], at location: CGPoint) -> Bool {
        let boardX = (Double(location.x) - model.state.panX) / max(model.state.zoom, 0.25)
        let boardY = (Double(location.y) - model.state.panY) / max(model.state.zoom, 0.25)
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        for (idx, p) in fileProviders.enumerated() {
            let slotX = boardX + Double(idx) * 268
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    model.onAddMedia?([url.path], CGPoint(x: slotX, y: boardY))
                }
            }
        }
        return true
    }
}

private struct MoodboardCardView: View {
    let item: MoodboardItem
    let selected: Bool
    let zoom: Double
    let ui: UIColors
    let onSelect: (Bool) -> Void
    let onEditNote: (String, String) -> Void
    let onResize: (Double, Double) -> Void
    let onTapColor: (String) -> Void

    @State private var editingTitle = ""
    @State private var editingBody = ""
    @State private var resizeStart: (w: Double, h: Double)?
    @State private var hoveringResize = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch item.kind {
            case .image, .clip:
                ZStack(alignment: .bottomLeading) {
                    if let path = item.filePath, let img = BoardThumbCache.shared.image(for: path, isVideo: item.kind == .clip) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ZStack {
                            ui.chassis
                            Image(systemName: item.kind == .clip ? "film" : "photo")
                                .font(.system(size: 22))
                                .foregroundStyle(ui.dim)
                        }
                    }
                    if !item.palette.isEmpty {
                        HStack(spacing: 3) {
                            ForEach(item.palette, id: \.self) { hex in
                                Button { onTapColor(hex) } label: {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(swiftColor(hex: hex))
                                        .frame(width: 14, height: 14)
                                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(.white.opacity(0.65), lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)
                                .help("Click to copy / apply \(hex)")
                            }
                        }
                        .padding(5)
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                    }
                }
                .clipped()
                cardFooter(badge: item.kind == .clip ? "CLIP" : "IMG", badgeColor: item.kind == .clip ? ui.catVideo : ui.catImage)

            case .pdf:
                ZStack {
                    ui.chassis
                    if let path = item.filePath, let img = BoardThumbCache.shared.pdfThumbnail(for: path) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(6)
                    } else {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 24))
                            .foregroundStyle(ui.catDocument)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                cardFooter(badge: "PDF", badgeColor: ui.catDocument)

            case .shader:
                excerptCard(badge: "SHADER", badgeColor: ui.catShader, icon: "sparkles.rectangle.stack", monospaced: true)

            case .markdown:
                excerptCard(badge: "MD", badgeColor: ui.catDocument, icon: "doc.text", monospaced: false)

            case .text:
                excerptCard(badge: "TXT", badgeColor: ui.catDocument, icon: "doc.plaintext", monospaced: true)

            case .swatch:
                let c = item.colorHex.flatMap(KramaCore.RGBColor.init(hex:)) ?? KramaCore.RGBColor(r: 1, g: 1, b: 1)
                swiftColor(c)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onTapColor(c.hex) }
                HStack {
                    Text(item.title)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ui.text)
                        .lineLimit(1)
                    Spacer()
                    Text(c.hex)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(ui.dim)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(ui.raised)

            case .note:
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        TextField("Title", text: $editingTitle)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(ui.text)
                            .textFieldStyle(.plain)
                            .onChange(of: editingTitle) { _, next in onEditNote(next, editingBody) }
                        Image(systemName: "note.text")
                            .font(.system(size: 9))
                            .foregroundStyle(ui.dim)
                    }
                    Rectangle().fill(ui.line).frame(height: 1)
                    TextEditor(text: $editingBody)
                        .font(.system(size: 10.5))
                        .scrollContentBackground(.hidden)
                        .foregroundStyle(ui.text)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onChange(of: editingBody) { _, next in onEditNote(editingTitle, next) }
                }
                .padding(.top, 8)
                .padding(.horizontal, 8)
                .padding(.bottom, 16)
                .background(ui.panel)
            }
        }
        .background(ui.panel)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? ui.accent : ui.line, lineWidth: selected ? 2 : 1))
        .overlay(alignment: .bottomTrailing) {
            resizeHandle
        }
        .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
        .onAppear {
            editingTitle = item.title
            editingBody = item.noteText ?? ""
        }
        .onChange(of: item.title) { _, next in
            if editingTitle != next { editingTitle = next }
        }
        .onChange(of: item.noteText) { _, next in
            let s = next ?? ""
            if editingBody != s { editingBody = s }
        }
        .onTapGesture {
            let cmdOrShift = NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)
            onSelect(cmdOrShift)
        }
    }

    private var resizeHandle: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .frame(width: 22, height: 22)
            Canvas { ctx, size in
                let col = (hoveringResize || resizeStart != nil || selected) ? ui.accent : ui.dim.opacity(0.65)
                var p = Path()
                p.move(to: CGPoint(x: size.width - 11, y: size.height - 3))
                p.addLine(to: CGPoint(x: size.width - 3, y: size.height - 11))
                p.move(to: CGPoint(x: size.width - 7, y: size.height - 3))
                p.addLine(to: CGPoint(x: size.width - 3, y: size.height - 7))
                ctx.stroke(p, with: .color(col), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
            .frame(width: 16, height: 16)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            hoveringResize = inside
            if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("boardSpace"))
                .onChanged { drag in
                    if resizeStart == nil {
                        resizeStart = (item.width, item.height)
                    }
                    let origin = resizeStart ?? (item.width, item.height)
                    let dw = Double(drag.translation.width) / max(zoom, 0.25)
                    let dh = Double(drag.translation.height) / max(zoom, 0.25)
                    onResize(origin.w + dw, origin.h + dh)
                }
                .onEnded { _ in
                    resizeStart = nil
                }
        )
        .help("Drag corner to resize card")
    }

    private func excerptCard(badge: String, badgeColor: Color, icon: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let path = item.filePath, let text = BoardThumbCache.shared.excerpt(for: path) {
                    Text(text)
                        .font(monospaced ? .system(size: 9.5, design: .monospaced) : .system(size: 10))
                        .foregroundStyle(ui.text.opacity(0.9))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(8)
                } else {
                    ZStack {
                        ui.chassis
                        Image(systemName: icon)
                            .font(.system(size: 22))
                            .foregroundStyle(badgeColor)
                    }
                }
            }
            .background(ui.chassis)
            .clipped()
            cardFooter(badge: badge, badgeColor: badgeColor)
        }
    }

    private func cardFooter(badge: String, badgeColor: Color) -> some View {
        HStack {
            Text(item.title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(ui.text)
                .lineLimit(1)
            Spacer()
            Text(badge)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(ui.raised)
    }
}

private struct BoardConnectorLayer: View {
    let items: [MoodboardItem]
    let connectors: [MoodboardConnector]
    let selectedConnectorID: String?
    let panX: Double
    let panY: Double
    let zoom: Double
    let ui: UIColors
    let onSelectConnector: (String) -> Void

    var body: some View {
        let itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ZStack(alignment: .topLeading) {
            ForEach(connectors) { conn in
                if let from = itemsByID[conn.fromID], let to = itemsByID[conn.toID] {
                    let isSel = (selectedConnectorID == conn.id)
                    let baseColor = isSel ? ui.accent : swiftColor(hex: conn.colorHex, fallback: ui.accent)
                    let p0 = CGPoint(
                        x: (from.x + from.width * 0.5) * zoom + panX,
                        y: (from.y + from.height * 0.5) * zoom + panY
                    )
                    let p3 = CGPoint(
                        x: (to.x + to.width * 0.5) * zoom + panX,
                        y: (to.y + to.height * 0.5) * zoom + panY
                    )
                    let dx = (p3.x - p0.x) * 0.42
                    let c1 = CGPoint(x: p0.x + dx, y: p0.y)
                    let c2 = CGPoint(x: p3.x - dx, y: p3.y)
                    let mid = CGPoint(x: (p0.x + p3.x) * 0.5, y: (p0.y + p3.y) * 0.5)

                    ZStack {
                        BezierArrowShape(start: p0, control1: c1, control2: c2, end: p3)
                            .stroke(baseColor.opacity(isSel ? 1.0 : 0.78), style: StrokeStyle(lineWidth: isSel ? 2.6 : 1.8, lineCap: .round))
                        ArrowheadShape(tip: p3, from: c2)
                            .fill(baseColor.opacity(isSel ? 1.0 : 0.85))
                        Circle()
                            .fill(ui.panel)
                            .overlay(Circle().stroke(baseColor, lineWidth: 1.4))
                            .frame(width: 10, height: 10)
                            .position(mid)
                            .onTapGesture { onSelectConnector(conn.id) }
                    }
                    .allowsHitTesting(true)
                }
            }
        }
    }
}

private struct BezierArrowShape: Shape {
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: control1, control2: control2)
        return path
    }
}

private struct ArrowheadShape: Shape {
    let tip: CGPoint
    let from: CGPoint

    func path(in rect: CGRect) -> Path {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let len: CGFloat = 10
        let spread: CGFloat = 0.44
        let p1 = CGPoint(x: tip.x - len * cos(angle - spread), y: tip.y - len * sin(angle - spread))
        let p2 = CGPoint(x: tip.x - len * cos(angle + spread), y: tip.y - len * sin(angle + spread))
        var path = Path()
        path.move(to: tip)
        path.addLine(to: p1)
        path.addLine(to: p2)
        path.closeSubpath()
        return path
    }
}
