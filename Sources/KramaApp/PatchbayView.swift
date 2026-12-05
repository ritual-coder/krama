import AppKit
import KramaCode
import KramaCore
import KramaWeb
import SwiftUI

/// Hosting view for the Patchbay lens so hidden/fading state never intercepts `CanvasView` clicks
/// (`close`/`minimize`/`solo`/divider resize) and Backspace/Delete deletes selected nodes or wires.
@MainActor
final class PatchbayHostingView: NSHostingView<PatchbayView> {
    private let patchbayModel: PatchbayModel

    init(model: PatchbayModel) {
        self.patchbayModel = model
        super.init(rootView: PatchbayView(model: model))
        wantsLayer = true
        layer?.masksToBounds = true
        registerForDraggedTypes(WebPaneView.acceptedFileDragTypes)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    @available(*, unavailable) required init(rootView: PatchbayView) { fatalError("not used") }

    private func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
        WebPaneView.droppedFileURLs(from: info)
            .filter { CanvasView.previewKind(for: $0) != nil }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedFiles(sender)
        guard !files.isEmpty else { return false }
        let local = convert(sender.draggingLocation, from: nil)
        let topY = isFlipped ? local.y : (bounds.height - local.y)
        // Patchbay topBar is 30 pt tall above the GeometryReader graph space.
        let screenX = Double(local.x)
        let screenY = Double(max(16, topY - 30))
        let z = Double(max(0.1, patchbayModel.zoom))
        let canvasX = (screenX - Double(patchbayModel.pan.width)) / z - Double(PatchbayModel.nodeWidth) * 0.5
        let canvasY = (screenY - Double(patchbayModel.pan.height)) / z - 70
        let handled = patchbayModel.onDropFiles?(files, Point2D(x: canvasX, y: canvasY)) ?? false
        if handled {
            window?.makeFirstResponder(self)
        }
        return handled
    }

    override var acceptsFirstResponder: Bool { !isHidden && alphaValue > 0.05 && bounds.width > 0 && bounds.height > 0 }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, alphaValue > 0.05, bounds.width > 0, bounds.height > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func keyDown(with event: NSEvent) {
        let isEditingText = (window?.firstResponder is NSTextView) || patchbayModel.editingNode != nil
        if !isEditingText && (event.keyCode == 51 || event.keyCode == 117), patchbayModel.deleteSelection() {
            return
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let topY = isFlipped ? local.y : (bounds.height - local.y)
        let graphBottom = 30.0 + Double(patchbayModel.viewportSize.height)
        guard patchbayModel.editingNode == nil,
              topY >= 30,
              topY <= graphBottom else {
            super.scrollWheel(with: event)
            return
        }
        if let hit = super.hitTest(local), (hit is NSTextView || hit.enclosingScrollView != nil) {
            super.scrollWheel(with: event)
            return
        }
        guard let next = CanvasZoomMath.cursorAnchoredScrollZoom(
            currentZoom: Double(patchbayModel.zoom),
            currentPan: Point2D(x: Double(patchbayModel.pan.width), y: Double(patchbayModel.pan.height)),
            cursorInCanvas: Point2D(x: Double(local.x), y: Double(topY - 30)),
            scrollingDeltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            minZoom: Double(PatchbayModel.minZoom),
            maxZoom: Double(PatchbayModel.maxZoom)
        ) else { return }
        patchbayModel.zoom = CGFloat(next.zoom)
        patchbayModel.pan = CGSize(width: next.pan.x, height: next.pan.y)
    }
}

/// Hosting view for Layer 3 Glass pinned cards: passes hits through when empty or hidden.
@MainActor
final class GlassHostingView: NSHostingView<PinnedGlassView> {
    private let patchbayModel: PatchbayModel

    init(model: PatchbayModel) {
        self.patchbayModel = model
        super.init(rootView: PinnedGlassView(model: model))
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    @available(*, unavailable) required init(rootView: PinnedGlassView) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, !patchbayModel.pinnedCards.isEmpty,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point)
    }
}

/// Per-node observable live telemetry & thumbnail so updating one node's preview or scalar
/// value never invalidates the whole Patchbay graph or wires in SwiftUI.
@MainActor @Observable
final class CardLiveState {
    var previewRevision: Int = 0
    var preview: CGImage?
    var scalarValue: Double?
    var dataSummary: String?
    var sparkline: [Double] = []
    var readout: String?
    var monitorHeader: String?
    var monitorLines: [String] = []
}

/// Observable view model for the Phase 7 Patchbay lens and Layer 3 Glass pin overlay.
@MainActor @Observable
final class PatchbayModel {
    struct NodeCard: Identifiable, Equatable {
        let id: NodeID
        var name: String
        var kind: String
        var position: Point2D
        var inputs: [KramaCore.Port]
        var outputs: [KramaCore.Port]
        var bypassed: Bool
        var frozen: Bool
        var pinned: Bool
        var isGroup: Bool
        var canEditSource: Bool
        var modPorts: Set<String> = []
        var exposedPorts: Set<String> = []
        var externalMods: [String] = []
    }

    struct WireLink: Identifiable, Equatable {
        var id: String { "\(isBusPatch ? "mod:" : "")\(fromID.raw.uuidString):\(fromPort)->\(toID.raw.uuidString):\(toPort)" }
        let fromID: NodeID
        let fromPort: String
        let toID: NodeID
        let toPort: String
        let type: WireType
        let isBusPatch: Bool
    }

    struct PinnedCard: Identifiable, Equatable {
        let id: NodeID
        var name: String
        var kind: String
        var bypassed: Bool
        var frozen: Bool
    }

    var ui = UIColors(KramaConfig().terminal)
    var cards: [NodeCard] = []
    var wires: [WireLink] = []
    var selectedNodeID: NodeID?
    var selectedNodeIDs: Set<NodeID> = []
    var selectedWireID: String?

    func selectOnly(_ id: NodeID?) {
        if id != nil { selectedWireID = nil }
        selectedNodeID = id
        selectedNodeIDs = id.map { [$0] } ?? []
    }

    func setSelection(_ ids: Set<NodeID>, primary: NodeID? = nil) {
        if !ids.isEmpty { selectedWireID = nil }
        selectedNodeIDs = ids
        if let primary, ids.contains(primary) {
            selectedNodeID = primary
        } else if let current = selectedNodeID, ids.contains(current) {
            // keep current primary if still inside selection
        } else {
            selectedNodeID = cards.first(where: { ids.contains($0.id) })?.id
        }
    }

    func toggleSelection(_ id: NodeID) {
        selectedWireID = nil
        if selectedNodeIDs.contains(id) {
            selectedNodeIDs.remove(id)
            if selectedNodeID == id {
                selectedNodeID = cards.first(where: { selectedNodeIDs.contains($0.id) })?.id
            }
        } else {
            selectedNodeIDs.insert(id)
            selectedNodeID = id
        }
    }

    @discardableResult
    func deleteSelection() -> Bool {
        if let wireID = selectedWireID,
           let wire = wires.first(where: { $0.id == wireID }) {
            onDisconnectWire?(wire)
            selectedWireID = nil
            return true
        }
        let idsToDelete = !selectedNodeIDs.isEmpty
            ? Array(selectedNodeIDs)
            : (selectedNodeID.map { [$0] } ?? [])
        guard !idsToDelete.isEmpty else { return false }
        for nodeID in idsToDelete {
            onDeleteNode?(nodeID)
        }
        clearSelection()
        return true
    }

    func clearSelection() {
        selectedNodeID = nil
        selectedNodeIDs.removeAll()
    }
    var hoveredWireID: String?
    var hoveredWireSummary: String = ""
    var activeGroupID: NodeID?
    var activeGroupName: String?
    var groups: [GraphGroup] = []
    var commandLog: [CommandLogEntry] = []
    var pinnedCards: [PinnedCard] = []

    @ObservationIgnored var liveStates: [NodeID: CardLiveState] = [:]
    @ObservationIgnored var viewportSize: CGSize = .zero

    func liveState(for id: NodeID) -> CardLiveState {
        if let existing = liveStates[id] { return existing }
        let created = CardLiveState()
        liveStates[id] = created
        return created
    }

    /// Top-left canvas position that centers a newly created node inside the user's current panned/zoomed viewport.
    func visibleCanvasCenter() -> Point2D? {
        guard viewportSize.width > 40, viewportSize.height > 40 else { return nil }
        let z = Double(max(0.1, zoom))
        let cx = (Double(viewportSize.width) * 0.5 - Double(pan.width)) / z
        let cy = (Double(viewportSize.height) * 0.5 - Double(pan.height)) / z
        return Point2D(x: cx - Double(Self.nodeWidth) * 0.5, y: cy - 85)
    }

    static let minZoom: CGFloat = 0.12
    static let maxZoom: CGFloat = 2.0

    var pan = CGSize.zero
    var zoom: CGFloat = 1.0

    /// Scales Patchbay zoom around the center of the current viewport.
    func zoomBy(factor: CGFloat) {
        let oldZoom = max(Self.minZoom, zoom)
        let nextZoom = min(max(oldZoom * factor, Self.minZoom), Self.maxZoom)
        guard abs(nextZoom - zoom) > 0.0001 else { return }
        if viewportSize.width > 40, viewportSize.height > 40 {
            let cx = viewportSize.width * 0.5
            let cy = viewportSize.height * 0.5
            let worldX = (cx - pan.width) / oldZoom
            let worldY = (cy - pan.height) / oldZoom
            pan = CGSize(width: cx - worldX * nextZoom, height: cy - worldY * nextZoom)
        }
        zoom = nextZoom
    }

    /// Pans and zooms so every node card in the current Patchbay graph fits inside the viewport.
    func fitAllNodes(padding: CGFloat = 48) {
        guard !cards.isEmpty, viewportSize.width > 40, viewportSize.height > 40 else {
            pan = .zero
            zoom = 1.0
            return
        }
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for card in cards {
            let x0 = CGFloat(card.position.x)
            let y0 = CGFloat(card.position.y)
            let x1 = x0 + Self.nodeWidth
            let y1 = y0 + cardHeight(for: card)
            minX = min(minX, x0)
            minY = min(minY, y0)
            maxX = max(maxX, x1)
            maxY = max(maxY, y1)
        }
        let contentW = max(1, maxX - minX)
        let contentH = max(1, maxY - minY)
        let availW = max(40, viewportSize.width - padding * 2)
        let availH = max(40, viewportSize.height - padding * 2)
        let fitZoom = min(max(min(availW / contentW, availH / contentH), Self.minZoom), 1.0)
        let centerX = (minX + maxX) * 0.5
        let centerY = (minY + maxY) * 0.5
        zoom = fitZoom
        pan = CGSize(
            width: viewportSize.width * 0.5 - centerX * fitZoom,
            height: viewportSize.height * 0.5 - centerY * fitZoom
        )
    }
    var drawerOpen = true
    var drawerTab: DrawerTab = .commands
    var editingNode: (id: NodeID, name: String, source: String)?
    var editingError: String?
    var editingDirty = false
    var editingIsCompiling = false
    @ObservationIgnored var editingLastSeenRevision = 0

    enum DrawerTab: String, CaseIterable {
        case commands = "Command Log"
        case scope = "Signal Scope"
    }

    // Callbacks into CanvasView
    @ObservationIgnored var onSelectNode: ((NodeID) -> Void)?
    @ObservationIgnored var onSelectWire: (() -> Void)?
    @ObservationIgnored var onMoveNode: ((NodeID, Point2D) -> Void)?
    @ObservationIgnored var onConnectPorts: ((NodeID, String, NodeID, String) -> Void)?
    @ObservationIgnored var onDisconnectWire: ((WireLink) -> Void)?
    @ObservationIgnored var onHideExposedParam: ((NodeID, String) -> Void)?
    @ObservationIgnored var onToggleBypass: ((NodeID) -> Void)?
    @ObservationIgnored var onToggleFreeze: ((NodeID) -> Void)?
    @ObservationIgnored var onTogglePin: ((NodeID) -> Void)?
    @ObservationIgnored var onDeleteNode: ((NodeID) -> Void)?
    @ObservationIgnored var onAddNode: ((String) -> Void)?
    @ObservationIgnored var onDropFiles: (([URL], Point2D) -> Bool)?
    @ObservationIgnored var onOpenGroup: ((NodeID?) -> Void)?
    @ObservationIgnored var onCreateGroup: (([NodeID]) -> Void)?
    @ObservationIgnored var onUngroup: ((NodeID) -> Void)?
    @ObservationIgnored var onBeginInlineEdit: ((NodeID) -> Void)?
    @ObservationIgnored var onLiveInlineEdit: ((NodeID, String) -> Void)?
    @ObservationIgnored var onSaveInlineEdit: ((NodeID, String) -> Bool)?
    @ObservationIgnored var onCloseInlineEdit: ((NodeID, Bool) -> Void)?
    @ObservationIgnored var onExportScript: (() -> Void)?
    @ObservationIgnored var onRunCommandText: ((String) -> Void)?

    static let nodeWidth: CGFloat = 232
    static let headerHeight: CGFloat = 28
    static let previewHeight: CGFloat = 94
    static let portsHeaderHeight: CGFloat = 15
    static let portRowHeight: CGFloat = 20

    func cardHeight(for card: NodeCard) -> CGFloat {
        let ports = max(1, max(card.inputs.count, card.outputs.count))
        let portBlock = Self.portsHeaderHeight + CGFloat(ports) * Self.portRowHeight + 10
        return Self.headerHeight + 1 + Self.previewHeight + 1 + portBlock
    }

    func portPosition(for card: NodeCard, portName: String, isOutput: Bool) -> CGPoint {
        let baseX = CGFloat(card.position.x)
        let baseY = CGFloat(card.position.y)
        let list = isOutput ? card.outputs : card.inputs
        let idx = list.firstIndex(where: { $0.name == portName }) ?? 0
        let x = isOutput ? (baseX + Self.nodeWidth - 9) : (baseX + 9)
        let y = baseY + Self.headerHeight + 1 + Self.previewHeight + 1 + 5 + Self.portsHeaderHeight + CGFloat(idx) * Self.portRowHeight + Self.portRowHeight * 0.5
        return CGPoint(x: x, y: y)
    }
}

/// Interactive Phase 7 Patchbay lens: live node cards, typed coloured wires, drag-to-connect,
/// inline source editing, GroupNode drill-in, Signal Scope & live `krm` Command Log.
struct PatchbayView: View {
    @Bindable var model: PatchbayModel
    @State private var dragWire: (nodeID: NodeID, portName: String, isOutput: Bool, type: WireType, anyType: Bool, startCanvas: CGPoint, currentScreen: CGPoint)?
    @State private var nodeDragStart: [NodeID: Point2D] = [:]
    @State private var panStart: CGSize?
    @State private var marqueeStart: CGPoint?
    @State private var marqueeCurrent: CGPoint?
    @State private var marqueeBaseSelection: Set<NodeID> = []
    @State private var hoverPoint: CGPoint = .zero
    @State private var inlineDraft = ""
    @State private var inlineLiveTimer: Timer?
    @State private var inlineJumpTarget: (line: Int, nonce: Int)?

    private var ui: UIColors { model.ui }

    private func toScreen(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: pt.x * model.zoom + model.pan.width, y: pt.y * model.zoom + model.pan.height)
    }

    private func toCanvas(_ pt: CGPoint) -> CGPoint {
        let z = max(0.1, model.zoom)
        return CGPoint(x: (pt.x - model.pan.width) / z, y: (pt.y - model.pan.height) / z)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
                .zIndex(100)
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    gridBackground(size: geo.size)
                        .gesture(
                            DragGesture(minimumDistance: 4, coordinateSpace: .named("patchbaySpace"))
                                .onChanged { val in
                                    if marqueeStart == nil && panStart == nil {
                                        if NSEvent.modifierFlags.contains(.command) {
                                            marqueeBaseSelection = NSEvent.modifierFlags.contains(.shift) ? model.selectedNodeIDs : []
                                            updateMarquee(start: val.startLocation, current: val.location)
                                            return
                                        }
                                        panStart = model.pan
                                    }
                                    if let start = marqueeStart {
                                        updateMarquee(start: start, current: val.location)
                                    } else {
                                        model.pan = CGSize(width: (panStart?.width ?? 0) + val.translation.width,
                                                           height: (panStart?.height ?? 0) + val.translation.height)
                                    }
                                }
                                .onEnded { _ in
                                    if marqueeStart != nil {
                                        finishMarquee()
                                    }
                                    panStart = nil
                                }
                        )

                    graphCanvas(size: geo.size)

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

                    if let wire = model.hoveredWireID.flatMap({ id in model.wires.first(where: { $0.id == id }) }) {
                        wireHoverTooltip(wire: wire)
                            .position(x: min(max(hoverPoint.x + 12, 110), max(120, geo.size.width - 110)),
                                      y: max(28, hoverPoint.y - 24))
                    }

                    if let edit = model.editingNode {
                        inlineEditorSheet(nodeID: edit.id, name: edit.name, availableSize: geo.size)
                            .padding(16)
                            .onDisappear {
                                inlineLiveTimer?.invalidate()
                                inlineLiveTimer = nil
                            }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .contentShape(Rectangle())
                .coordinateSpace(name: "patchbaySpace")
                .clipped()
                .onAppear { model.viewportSize = geo.size }
                .onChange(of: geo.size) { _, next in model.viewportSize = next }
                .onContinuousHover { phase in
                    if case .active(let pt) = phase {
                        hoverPoint = pt
                        updateHoveredWire(at: pt)
                    } else if case .ended = phase {
                        model.hoveredWireID = nil
                    }
                }
            }
            .clipped()
            .zIndex(1)
            if model.drawerOpen {
                bottomDrawer
            }
        }
        .background(ui.chassis)
        .environment(\.ui, ui)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Button { model.onOpenGroup?(nil) } label: {
                    Text("PATCHBAY")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(model.activeGroupID == nil ? ui.accent : ui.dim)
                }
                .buttonStyle(.plain)
                if let gName = model.activeGroupName, let gid = model.activeGroupID {
                    Text("/").foregroundStyle(ui.faint)
                    Text(gName.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ui.secondaryAccent)
                    Button { model.onUngroup?(gid) } label: {
                        CompactLabel(title: "Ungroup", systemImage: "square.stack.3d.up.slash")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(ui.text)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Dissolve this group and restore its member nodes on the canvas")
                }
            }

            Rectangle().fill(ui.line).frame(width: 1, height: 14)

            Menu {
                nodeCategoryMenuContent()
            } label: {
                Text("Nodes")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(ui.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if model.selectedNodeIDs.count > 1 {
                Text("\(model.selectedNodeIDs.count) selected")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ui.accent)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(ui.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.accent.opacity(0.45), lineWidth: 1))

                Button {
                    let ordered = model.cards.map(\.id).filter { model.selectedNodeIDs.contains($0) }
                    model.onCreateGroup?(ordered)
                } label: {
                    CompactLabel(title: "Group", systemImage: "square.stack.3d.down.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Wrap the \(model.selectedNodeIDs.count) selected nodes in a GroupNode")

                Button {
                    let ids = Array(model.selectedNodeIDs)
                    model.clearSelection()
                    for id in ids { model.onDeleteNode?(id) }
                } label: {
                    CompactLabel(title: "Delete (\(model.selectedNodeIDs.count))", systemImage: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.statusDanger)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusDanger.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Delete selected nodes (Backspace / Delete)")
            } else if let sel = model.selectedNodeID {
                if model.cards.first(where: { $0.id == sel })?.isGroup == true {
                    Button { model.onUngroup?(sel) } label: {
                        CompactLabel(title: "Ungroup", systemImage: "square.stack.3d.up.slash")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(ui.secondaryAccent)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.secondaryAccent.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Dissolve selected group and restore its member nodes")
                } else {
                    Button { model.onCreateGroup?([sel]) } label: {
                        CompactLabel(title: "Group", systemImage: "square.stack.3d.down.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(ui.text)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Wrap selected node & upstream dependencies in a reusable GroupNode")
                }

                Button {
                    model.clearSelection()
                    model.onDeleteNode?(sel)
                } label: {
                    CompactLabel(title: "Delete", systemImage: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.statusDanger)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusDanger.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Delete selected node (Backspace / Delete)")
            }

            if let wireID = model.selectedWireID, let wire = model.wires.first(where: { $0.id == wireID }) {
                Button {
                    model.onDisconnectWire?(wire)
                    model.selectedWireID = nil
                } label: {
                    CompactLabel(title: "Disconnect Wire", systemImage: "scissors")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ui.statusDanger)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(ui.panel, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusDanger.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Disconnect Wire")
            }

            Spacer()

            HStack(spacing: 4) {
                Button { model.zoomBy(factor: 0.8) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .help("Zoom out Patchbay graph")
                Text("\(Int((model.zoom * 100).rounded()))%")
                    .font(.system(size: 10)).monospacedDigit().foregroundStyle(ui.dim).frame(width: 36)
                Button { model.zoomBy(factor: 1.25) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .help("Zoom in Patchbay graph")
                Button { model.fitAllNodes() } label: {
                    Text("Fit").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                }
                .help("Fit all nodes in view")
                Button {
                    model.pan = .zero
                    model.zoom = 1.0
                } label: {
                    Text("Reset").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                }
                .help("Reset Patchbay pan & zoom to 100%")
            }
            .buttonStyle(.plain)

            Rectangle().fill(ui.line).frame(width: 1, height: 14)

            Button { model.drawerOpen.toggle() } label: {
                CompactLabel(title: model.drawerOpen ? "Hide Drawer" : "Drawer", systemImage: "rectangle.bottomthird.inset.filled")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(model.drawerOpen ? ui.accent : ui.dim)
            }
            .buttonStyle(.plain)
            .help(model.drawerOpen ? "Hide Drawer" : "Open Patchbay Drawer")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(ui.raised)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { Rectangle().fill(ui.line).frame(height: 1) }
    }

    private func gridBackground(size: CGSize) -> some View {
        Canvas { ctx, sz in
            var step: CGFloat = max(1, 24 * model.zoom)
            while step < 16 { step *= 2 }
            var ox = model.pan.width.truncatingRemainder(dividingBy: step)
            if ox < 0 { ox += step }
            var oy = model.pan.height.truncatingRemainder(dividingBy: step)
            if oy < 0 { oy += step }
            ctx.fill(Path(CGRect(origin: .zero, size: sz)), with: .color(ui.chassis))
            var path = Path()
            var x = ox
            while x < sz.width {
                var y = oy
                while y < sz.height {
                    path.addEllipse(in: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5))
                    y += step
                }
                x += step
            }
            ctx.fill(path, with: .color(ui.line.opacity(0.65)))
        }
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture(count: 2, coordinateSpace: .named("patchbaySpace"))
                .onEnded { val in
                    if let wid = nearestWireID(at: val.location),
                       let wire = model.wires.first(where: { $0.id == wid }) {
                        model.onDisconnectWire?(wire)
                        model.selectedWireID = nil
                        model.hoveredWireID = nil
                    }
                }
        )
        .simultaneousGesture(
            SpatialTapGesture(count: 1, coordinateSpace: .named("patchbaySpace"))
                .onEnded { val in
                    if let wid = nearestWireID(at: val.location) {
                        model.selectedWireID = wid
                        model.clearSelection()
                        model.onSelectWire?()
                    } else if marqueeStart == nil && !NSEvent.modifierFlags.contains(.command) {
                        model.clearSelection()
                        model.selectedWireID = nil
                    }
                }
        )
        .contextMenu {
            if let wid = model.hoveredWireID ?? model.selectedWireID,
               let wire = model.wires.first(where: { $0.id == wid }) {
                Button("Disconnect Wire") {
                    model.onDisconnectWire?(wire)
                    if model.selectedWireID == wid { model.selectedWireID = nil }
                    if model.hoveredWireID == wid { model.hoveredWireID = nil }
                }
                Divider()
            }
            Menu("Add Node") {
                nodeCategoryMenuContent()
            }
            Button("Fit All Nodes") {
                model.fitAllNodes()
            }
            Button("Reset Pan & Zoom") {
                model.pan = .zero
                model.zoom = 1.0
            }
            Button(model.drawerOpen ? "Hide Bottom Drawer" : "Show Bottom Drawer") {
                model.drawerOpen.toggle()
            }
        }
    }

    private func graphCanvas(size: CGSize) -> some View {
        let cardsByID = Dictionary(uniqueKeysWithValues: model.cards.map { ($0.id, $0) })
        return ZStack(alignment: .topLeading) {
            // Typed coloured wires layer (screen coordinates)
            Canvas { ctx, _ in
                for wire in model.wires {
                    guard let fromCard = cardsByID[wire.fromID],
                          let toCard = cardsByID[wire.toID] else { continue }
                    let p0 = toScreen(model.portPosition(for: fromCard, portName: wire.fromPort, isOutput: true))
                    let p1 = toScreen(model.portPosition(for: toCard, portName: wire.toPort, isOutput: false))
                    let path = bezierWire(from: p0, to: p1)
                    let selected = model.selectedWireID == wire.id || model.hoveredWireID == wire.id
                    let color = ui.wireColor(for: wire.type)
                    ctx.stroke(path, with: .color(color.opacity(selected ? 1.0 : 0.82)),
                               style: StrokeStyle(lineWidth: selected ? 3.2 : 2.0, lineCap: .round,
                                                  dash: wire.isBusPatch ? [5, 4] : []))
                }
                if let drag = dragWire {
                    let s = toScreen(drag.startCanvas)
                    let path = drag.isOutput ? bezierWire(from: s, to: drag.currentScreen) : bezierWire(from: drag.currentScreen, to: s)
                    ctx.stroke(path, with: .color(ui.wireColor(for: drag.type)),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [4, 3]))
                }
            }
            .allowsHitTesting(false)

            // Clickable wire midpoint handle & one-click disconnect pill (kept above cards)
            ForEach(model.wires) { wire in
                if let fromCard = cardsByID[wire.fromID],
                   let toCard = cardsByID[wire.toID] {
                    let p0 = toScreen(model.portPosition(for: fromCard, portName: wire.fromPort, isOutput: true))
                    let p1 = toScreen(model.portPosition(for: toCard, portName: wire.toPort, isOutput: false))
                    let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                    let active = model.selectedWireID == wire.id || model.hoveredWireID == wire.id
                    ZStack {
                        if active {
                            Button {
                                model.onDisconnectWire?(wire)
                                if model.selectedWireID == wire.id { model.selectedWireID = nil }
                                if model.hoveredWireID == wire.id { model.hoveredWireID = nil }
                            } label: {
                                Text("✕")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(ui.chassis)
                                    .frame(width: 18, height: 18)
                                    .background(ui.wireColor(for: wire.type), in: Circle())
                                    .overlay(Circle().stroke(ui.chassis, lineWidth: 1.5))
                            }
                            .buttonStyle(.plain)
                            .help("Disconnect wire (or double-click / Backspace)")
                        } else {
                            Circle()
                                .fill(ui.wireColor(for: wire.type).opacity(0.45))
                                .frame(width: 11, height: 11)
                                .onTapGesture {
                                    model.selectedWireID = wire.id
                                    model.clearSelection()
                                    model.onSelectWire?()
                                }
                        }
                    }
                    .position(mid)
                    .zIndex(active ? 25 : 15)
                }
            }

            // Node cards positioned directly in transformed viewport space so hit-testing never clips on zoom/pan
            ForEach(model.cards) { card in
                let center = toScreen(CGPoint(x: CGFloat(card.position.x) + PatchbayModel.nodeWidth / 2,
                                              y: CGFloat(card.position.y) + model.cardHeight(for: card) / 2))
                nodeCardView(card)
                    .scaleEffect(model.zoom, anchor: .center)
                    .position(center)
                    .zIndex((model.selectedNodeIDs.contains(card.id) || model.selectedNodeID == card.id) ? 10 : 1)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func nodeCardView(_ card: PatchbayModel.NodeCard) -> some View {
        let selected = model.selectedNodeIDs.contains(card.id) || model.selectedNodeID == card.id
        let catColor = ui.patchbayCategoryColor(forKind: card.kind)
        return VStack(spacing: 0) {
            // Header
            HStack(spacing: 5) {
                Circle().fill(catColor).frame(width: 7, height: 7)
                Text(card.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(card.bypassed ? ui.dim : ui.text)
                    .lineLimit(1)
                Spacer(minLength: 2)
                badgeButton("B", on: card.bypassed, tint: ui.statusWarning, help: "Bypass node") { model.onToggleBypass?(card.id) }
                badgeButton("F", on: card.frozen, tint: ui.catVideo, help: "Freeze node output") { model.onToggleFreeze?(card.id) }
                badgeButton("P", on: card.pinned, tint: ui.accent, help: "Pin to Glass layer") { model.onTogglePin?(card.id) }
                if card.canEditSource {
                    badgeButton("</>", on: false, tint: ui.catCode, help: "Edit source inline") {
                        model.onBeginInlineEdit?(card.id)
                    }
                }
                if card.isGroup {
                    badgeButton("→", on: false, tint: ui.secondaryAccent, help: "Open group sub-graph") {
                        model.onOpenGroup?(card.id)
                    }
                }
                badgeButton("✕", on: false, tint: ui.statusDanger, help: "Delete node") {
                    model.onDeleteNode?(card.id)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: PatchbayModel.headerHeight)
            .background(catColor.opacity(selected ? 0.22 : 0.12))
            .contentShape(Rectangle())
            .gesture(nodeDragGesture(for: card))
            .onTapGesture(count: 2) {
                if card.canEditSource { model.onBeginInlineEdit?(card.id) }
                else if card.isGroup { model.onOpenGroup?(card.id) }
            }
            .onTapGesture { selectCard(card.id) }

            Rectangle().fill(ui.line).frame(height: 1)

            // Live Preview / Scope Body (isolated observation per card)
            CardPreviewBodyView(card: card, live: model.liveState(for: card.id), ui: ui)
                .frame(height: PatchbayModel.previewHeight)
                .contentShape(Rectangle())
                .gesture(nodeDragGesture(for: card))
                .onTapGesture(count: 2) {
                    if card.canEditSource { model.onBeginInlineEdit?(card.id) }
                    else if card.isGroup { model.onOpenGroup?(card.id) }
                }
                .onTapGesture { selectCard(card.id) }

            Rectangle().fill(ui.line).frame(height: 1)

            // Inputs & Outputs rows
            let rows = max(card.inputs.count, card.outputs.count)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text(card.inputs.isEmpty ? "IN (—)" : "IN (\(card.inputs.count))")
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ui.faint)
                    Spacer(minLength: 4)
                    Text(card.outputs.isEmpty ? "OUT (—)" : "OUT (\(card.outputs.count))")
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ui.faint)
                }
                .padding(.horizontal, 4)
                .frame(height: PatchbayModel.portsHeaderHeight)

                ForEach(0..<max(1, rows), id: \.self) { idx in
                    HStack(spacing: 0) {
                        if idx < card.inputs.count {
                            let inp = card.inputs[idx]
                            portView(card: card, port: inp, isOutput: false)
                        }
                        Spacer(minLength: 4)
                        if idx < card.outputs.count {
                            let outp = card.outputs[idx]
                            portView(card: card, port: outp, isOutput: true)
                        }
                    }
                    .frame(height: PatchbayModel.portRowHeight)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
            .background(ui.panel)
        }
        .frame(width: PatchbayModel.nodeWidth)
        .background(ui.panel)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(selected ? ui.accent : (card.pinned ? ui.secondaryAccent : ui.line), lineWidth: selected ? 1.8 : 1)
        )
        .contextMenu {
            Button(card.bypassed ? "Unbypass" : "Bypass") { model.onToggleBypass?(card.id) }
            Button(card.frozen ? "Unfreeze" : "Freeze") { model.onToggleFreeze?(card.id) }
            Button(card.pinned ? "Unpin from Glass" : "Pin to Glass") { model.onTogglePin?(card.id) }
            if card.canEditSource {
                Button("Edit Source </>") { model.onBeginInlineEdit?(card.id) }
            }
            if card.isGroup {
                Button("Open Group") { model.onOpenGroup?(card.id) }
                Button("Ungroup") { model.onUngroup?(card.id) }
            }
            if model.selectedNodeIDs.count > 1 && model.selectedNodeIDs.contains(card.id) {
                Button("Group \(model.selectedNodeIDs.count) Selected Nodes") {
                    let ordered = model.cards.map(\.id).filter { model.selectedNodeIDs.contains($0) }
                    model.onCreateGroup?(ordered)
                }
                Divider()
                Button("Delete \(model.selectedNodeIDs.count) Selected Nodes") {
                    let ids = Array(model.selectedNodeIDs)
                    model.clearSelection()
                    for id in ids { model.onDeleteNode?(id) }
                }
            } else {
                Button("Group with Upstream") { model.onCreateGroup?([card.id]) }
                Divider()
                Button("Delete Node") {
                    model.onDeleteNode?(card.id)
                }
            }
        }
    }

    private func selectCard(_ id: NodeID) {
        model.selectedWireID = nil
        if NSEvent.modifierFlags.contains(.command) {
            model.toggleSelection(id)
            if let primary = model.selectedNodeID {
                model.onSelectNode?(primary)
            }
        } else {
            model.selectOnly(id)
            model.onSelectNode?(id)
        }
    }

    private func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func updateMarquee(start: CGPoint, current: CGPoint) {
        marqueeStart = start
        marqueeCurrent = current
        let rect = normalizedRect(from: start, to: current)
        var hit = marqueeBaseSelection
        var firstHit: NodeID?
        for card in model.cards {
            let tl = toScreen(CGPoint(x: card.position.x, y: card.position.y))
            let w = PatchbayModel.nodeWidth * model.zoom
            let h = model.cardHeight(for: card) * model.zoom
            if CGRect(x: tl.x, y: tl.y, width: w, height: h).intersects(rect) {
                hit.insert(card.id)
                if firstHit == nil { firstHit = card.id }
            }
        }
        model.selectedWireID = nil
        model.setSelection(hit, primary: firstHit)
    }

    private func finishMarquee() {
        let primary = model.selectedNodeID
        marqueeStart = nil
        marqueeCurrent = nil
        marqueeBaseSelection.removeAll()
        if let primary {
            model.onSelectNode?(primary)
        }
    }

    private func nodeDragGesture(for card: PatchbayModel.NodeCard) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("patchbaySpace"))
            .onChanged { val in
                if let start = marqueeStart {
                    updateMarquee(start: start, current: val.location)
                    return
                }
                if nodeDragStart.isEmpty {
                    if NSEvent.modifierFlags.contains(.command) {
                        marqueeBaseSelection = NSEvent.modifierFlags.contains(.shift) ? model.selectedNodeIDs : []
                        updateMarquee(start: val.startLocation, current: val.location)
                        return
                    }
                    let dragIDs: Set<NodeID> = model.selectedNodeIDs.contains(card.id)
                        ? model.selectedNodeIDs
                        : [card.id]
                    if !model.selectedNodeIDs.contains(card.id) || model.selectedNodeID != card.id {
                        model.setSelection(dragIDs, primary: card.id)
                        model.onSelectNode?(card.id)
                    }
                    for c in model.cards where dragIDs.contains(c.id) {
                        nodeDragStart[c.id] = c.position
                    }
                }
                let z = Double(max(0.1, model.zoom))
                let dx = Double(val.translation.width) / z
                let dy = Double(val.translation.height) / z
                for (id, origin) in nodeDragStart {
                    model.onMoveNode?(id, Point2D(x: origin.x + dx, y: origin.y + dy))
                }
            }
            .onEnded { _ in
                if marqueeStart != nil {
                    finishMarquee()
                }
                nodeDragStart.removeAll()
            }
    }

    private func portView(card: PatchbayModel.NodeCard, port: KramaCore.Port, isOutput: Bool) -> some View {
        let color = port.anyType ? ui.text : ui.wireColor(for: port.type)
        let compatible: Bool = {
            guard let drag = dragWire else { return true }
            return isOutput != drag.isOutput && drag.nodeID != card.id
                && (drag.type == port.type || port.anyType || drag.anyType)
        }()
        let isModInput = !isOutput && card.modPorts.contains(port.name)
        let isExposedInput = !isOutput && card.exposedPorts.contains(port.name)
        let multiWireCount = (!isOutput && port.multiple)
            ? model.wires.filter { $0.toID == card.id && $0.toPort == port.name && !$0.isBusPatch }.count
            : 0
        return HStack(spacing: 5) {
            if !isOutput {
                if isModInput {
                    ZStack {
                        Circle().fill(ui.secondaryAccent.opacity(0.28)).frame(width: 10, height: 10)
                        Circle().fill(color.opacity(compatible ? 1 : 0.25)).frame(width: 5, height: 5)
                    }
                    .overlay(Circle().stroke(ui.secondaryAccent, lineWidth: 1))
                    Text("MOD")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(ui.secondaryAccent)
                        .padding(.horizontal, 3).padding(.vertical, 0.5)
                        .background(ui.secondaryAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 2))
                } else if isExposedInput {
                    ZStack {
                        Circle().fill(ui.chassis).frame(width: 10, height: 10)
                        Circle().fill(color.opacity(compatible ? 0.85 : 0.25)).frame(width: 4, height: 4)
                    }
                    .overlay(Circle().stroke(ui.secondaryAccent.opacity(compatible ? 0.9 : 0.3), lineWidth: 1.2))
                    Text("+")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(ui.secondaryAccent)
                        .padding(.horizontal, 3).padding(.vertical, 0.5)
                        .background(ui.secondaryAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 2))
                } else if port.anyType {
                    ZStack {
                        Circle().fill(ui.chassis).frame(width: 10, height: 10)
                        Circle().fill(ui.accent.opacity(compatible ? 1 : 0.25)).frame(width: 4, height: 4)
                    }
                    .overlay(Circle().stroke(ui.text.opacity(compatible ? 0.9 : 0.25), lineWidth: 1.4))
                } else if port.multiple {
                    Capsule()
                        .fill(color.opacity(compatible ? 1 : 0.25))
                        .frame(width: 8, height: 13)
                        .overlay(Capsule().stroke(ui.chassis, lineWidth: 1.2))
                } else {
                    Circle()
                        .fill(color.opacity(compatible ? 1 : 0.25))
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(ui.chassis, lineWidth: 1))
                }
            }
            Text(port.name)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(compatible ? ((isModInput || isExposedInput || port.anyType) ? ui.text : ui.dim) : ui.faint)
                .lineLimit(1)
            if multiWireCount > 1 {
                Text("×\(multiWireCount)")
                    .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
                    .padding(.horizontal, 3).padding(.vertical, 0.5)
                    .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 2))
            }
            if isOutput {
                if port.anyType {
                    ZStack {
                        Circle().fill(ui.chassis).frame(width: 10, height: 10)
                        Circle().fill(ui.accent.opacity(compatible ? 1 : 0.25)).frame(width: 4, height: 4)
                    }
                    .overlay(Circle().stroke(ui.text.opacity(compatible ? 0.9 : 0.25), lineWidth: 1.4))
                } else {
                    Circle()
                        .fill(color.opacity(compatible ? 1 : 0.25))
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(ui.chassis, lineWidth: 1))
                }
            }
        }
        .frame(height: PatchbayModel.portRowHeight)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .contextMenu {
            if isExposedInput {
                Button("Hide Exposed Parameter") {
                    model.onHideExposedParam?(card.id, port.name)
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("patchbaySpace"))
                .onChanged { val in
                    let startCanvas = model.portPosition(for: card, portName: port.name, isOutput: isOutput)
                    dragWire = (card.id, port.name, isOutput, port.type, port.anyType, startCanvas, val.location)
                }
                .onEnded { val in
                    let startCanvas = model.portPosition(for: card, portName: port.name, isOutput: isOutput)
                    let dropCanvas = toCanvas(val.location)
                    if let target = hitPort(at: dropCanvas, wantOutput: !isOutput, type: port.type, anyType: port.anyType, excluding: card.id) {
                        if isOutput {
                            model.onConnectPorts?(card.id, port.name, target.cardID, target.portName)
                        } else {
                            model.onConnectPorts?(target.cardID, target.portName, card.id, port.name)
                        }
                    } else if !isOutput,
                              hypot(dropCanvas.x - startCanvas.x, dropCanvas.y - startCanvas.y) > 18,
                              let existingWire = model.wires.first(where: { $0.toID == card.id && $0.toPort == port.name }) {
                        // Pulling an already-wired input port into empty canvas disconnects that wire.
                        model.onDisconnectWire?(existingWire)
                        if model.selectedWireID == existingWire.id { model.selectedWireID = nil }
                    }
                    dragWire = nil
                }
        )
    }

    private func hitPort(at point: CGPoint, wantOutput: Bool, type: WireType, anyType: Bool, excluding: NodeID) -> (cardID: NodeID, portName: String)? {
        var best: (cardID: NodeID, portName: String, dist: CGFloat)?
        for card in model.cards where card.id != excluding {
            let ports = wantOutput ? card.outputs : card.inputs
            for port in ports where port.type == type || port.anyType || anyType {
                let pos = model.portPosition(for: card, portName: port.name, isOutput: wantOutput)
                let d = hypot(pos.x - point.x, pos.y - point.y)
                if d <= 40 && (best == nil || d < best!.dist) {
                    best = (card.id, port.name, d)
                }
            }
        }
        return best.map { ($0.cardID, $0.portName) }
    }

    private func badgeButton(_ text: String, on: Bool, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(on ? ui.chassis : ui.dim)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(on ? tint : ui.chassis, in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(on ? tint : ui.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func bezierWire(from p0: CGPoint, to p1: CGPoint) -> Path {
        var path = Path()
        path.move(to: p0)
        let dx = max(44 * model.zoom, abs(p1.x - p0.x) * 0.5)
        path.addCurve(to: p1,
                      control1: CGPoint(x: p0.x + dx, y: p0.y),
                      control2: CGPoint(x: p1.x - dx, y: p1.y))
        return path
    }

    private func nearestWireID(at screenPoint: CGPoint) -> String? {
        let pt = toCanvas(screenPoint)
        let cardsByID = Dictionary(uniqueKeysWithValues: model.cards.map { ($0.id, $0) })
        var bestID: String?
        var bestDist: CGFloat = 14
        for wire in model.wires {
            guard let fromCard = cardsByID[wire.fromID],
                  let toCard = cardsByID[wire.toID] else { continue }
            let p0 = model.portPosition(for: fromCard, portName: wire.fromPort, isOutput: true)
            let p1 = model.portPosition(for: toCard, portName: wire.toPort, isOutput: false)
            let dx = max(44, abs(p1.x - p0.x) * 0.5)
            let c1 = CGPoint(x: p0.x + dx, y: p0.y)
            let c2 = CGPoint(x: p1.x - dx, y: p1.y)
            for s in 0...16 {
                let t = CGFloat(s) / 16.0
                let mt = 1 - t
                let bx = mt * mt * mt * p0.x + 3 * mt * mt * t * c1.x + 3 * mt * t * t * c2.x + t * t * t * p1.x
                let by = mt * mt * mt * p0.y + 3 * mt * mt * t * c1.y + 3 * mt * t * t * c2.y + t * t * t * p1.y
                let d = hypot(bx - pt.x, by - pt.y)
                if d < bestDist { bestDist = d; bestID = wire.id }
            }
        }
        return bestID
    }

    private func updateHoveredWire(at screenPoint: CGPoint) {
        let bestID = nearestWireID(at: screenPoint)
        if model.hoveredWireID != bestID { model.hoveredWireID = bestID }
    }

    private func wireHoverTooltip(wire: PatchbayModel.WireLink) -> some View {
        let fromName = model.cards.first(where: { $0.id == wire.fromID })?.name ?? "?"
        let toName = model.cards.first(where: { $0.id == wire.toID })?.name ?? "?"
        return HStack(spacing: 6) {
            Circle().fill(ui.wireColor(for: wire.type)).frame(width: 6, height: 6)
            Text(wire.isBusPatch
                 ? "\(fromName).\(wire.fromPort) ⇢ \(toName).\(wire.toPort) (MOD)"
                 : "\(fromName).\(wire.fromPort) → \(toName).\(wire.toPort)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(ui.text)
            if !model.hoveredWireSummary.isEmpty {
                Text(model.hoveredWireSummary)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ui.wireColor(for: wire.type))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(ui.raised.opacity(0.96), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
        .allowsHitTesting(false)
    }

    private func inlineEditorSheet(nodeID: NodeID, name: String, availableSize: CGSize) -> some View {
        let sheetHeight = min(560, max(300, availableSize.height - 32))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("SOURCE — \(name)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ui.catCode)
                if model.editingDirty {
                    Text("● Unsaved")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ui.accent)
                } else {
                    Text("Saved")
                        .font(.system(size: 10))
                        .foregroundStyle(ui.dim)
                }
                Spacer()
                Button("Save (⌘S)") {
                    _ = model.onSaveInlineEdit?(nodeID, inlineDraft)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ui.accent)
                .buttonStyle(.plain)
                Button("Save & Close") {
                    if model.onSaveInlineEdit?(nodeID, inlineDraft) ?? true {
                        model.editingNode = nil
                    }
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ui.secondaryAccent)
                .buttonStyle(.plain)
                Button("Close") {
                    let wasDirty = model.editingDirty
                    model.onCloseInlineEdit?(nodeID, wasDirty)
                    model.editingNode = nil
                }
                .font(.system(size: 10.5))
                .foregroundStyle(ui.dim)
                .buttonStyle(.plain)
            }

            HStack(spacing: 12) {
                InlineSourceCodeView(
                    text: $inlineDraft,
                    palette: ui.palette,
                    errorText: model.editingError,
                    jumpTarget: inlineJumpTarget,
                    isShaderSource: Self.isShaderFileName(name),
                    onTextChanged: { updated in
                        model.editingDirty = true
                        model.editingIsCompiling = true
                        inlineLiveTimer?.invalidate()
                        inlineLiveTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { _ in
                            Task { @MainActor in
                                model.onLiveInlineEdit?(nodeID, updated)
                            }
                        }
                    },
                    onSaveShortcut: {
                        _ = model.onSaveInlineEdit?(nodeID, inlineDraft)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(Rectangle().stroke(model.editingError != nil ? ui.statusDanger.opacity(0.8) : ui.line, lineWidth: 1))

                InlineEditorPreviewPane(
                    nodeName: name,
                    live: model.liveState(for: nodeID),
                    errorText: model.editingError,
                    isCompiling: model.editingIsCompiling,
                    ui: ui,
                    onJumpToError: {
                        if let err = model.editingError, let line = CodeEditor.errorLine(err) {
                            let nextNonce = (inlineJumpTarget?.nonce ?? 0) + 1
                            inlineJumpTarget = (line, nextNonce)
                        }
                    }
                )
                .frame(width: min(400, max(250, availableSize.width * 0.38)))
                .frame(maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: sheetHeight)
        .background(ui.raised, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(model.editingError != nil ? ui.statusDanger : ui.accent, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.45), radius: 12)
        .onAppear { inlineDraft = model.editingNode?.source ?? "" }
        .onChange(of: model.editingNode?.id) { oldID, newID in
            inlineLiveTimer?.invalidate()
            inlineLiveTimer = nil
            if let oldID, oldID != newID, model.editingDirty {
                _ = model.onSaveInlineEdit?(oldID, inlineDraft)
            }
            model.editingDirty = false
            inlineDraft = model.editingNode?.source ?? ""
            inlineJumpTarget = nil
        }
    }

    private var bottomDrawer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(ui.line).frame(height: 1)
            HStack(spacing: 10) {
                ForEach(PatchbayModel.DrawerTab.allCases, id: \.self) { tab in
                    Button { model.drawerTab = tab } label: {
                        Text(tab.rawValue.uppercased())
                            .font(.system(size: 9.5, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(model.drawerTab == tab ? ui.accent : ui.dim)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Button { model.onExportScript?() } label: {
                    CompactLabel(title: "Export Script", systemImage: "doc.text")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.secondaryAccent)
                }
                .buttonStyle(.plain)
                .help("Run krm studio export-script")
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(ui.raised)

            if model.drawerTab == .commands {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if model.commandLog.isEmpty {
                            Text("Drag wires, bypass nodes, or patch signals to record `krm` commands here.")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(ui.faint)
                                .padding(8)
                        } else {
                            ForEach(model.commandLog.reversed()) { entry in
                                HStack(spacing: 8) {
                                    Text("$ \(entry.command)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(ui.text)
                                        .textSelection(.enabled)
                                    Spacer()
                                    Button("Re-run") { model.onRunCommandText?(entry.command) }
                                        .font(.system(size: 9))
                                        .foregroundStyle(ui.accent)
                                        .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 2)
                            }
                        }
                    }
                }
                .frame(height: 106)
                .background(ui.panel)
            } else {
                signalScopeView
                    .frame(height: 106)
                    .background(ui.panel)
            }
        }
    }

    private var signalScopeView: some View {
        let traceCards = model.cards.filter { !model.liveState(for: $0.id).sparkline.isEmpty }
        return Group {
            if traceCards.isEmpty {
                Text("No active signal traces yet. Add an LFO, Clock, Spread, or Audio patch to plot live waves.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(ui.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(traceCards) { node in
                            ScopeTraceCardView(name: node.name, live: model.liveState(for: node.id), ui: ui)
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }
        }
    }

    private static let menuDotCache = MenuDotCache()

    private func menuDot(for category: Theme.PatchbayNodeCategory) -> NSImage {
        let rgb = ui.palette.patchbayCategoryColor(for: category)
        return Self.menuDotCache.dot(hex: rgb.hex, color: NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1))
    }

    @ViewBuilder private func nodeCategoryMenuContent() -> some View {
        ForEach(Array(Theme.PatchbayNodeCategory.allCases.enumerated()), id: \.element) { idx, category in
            Menu {
                if category.menuKinds.isEmpty {
                    Text(category.summary)
                        .disabled(true)
                    Divider()
                    Text("No nodes yet")
                        .disabled(true)
                } else {
                    ForEach(category.menuKinds, id: \.self) { kind in
                        Button {
                            model.onAddNode?(kind)
                        } label: {
                            Label {
                                Text(kindLabel(kind))
                            } icon: {
                                Image(nsImage: menuDot(for: category))
                            }
                        }
                    }
                }
            } label: {
                Label {
                    Text("\(idx + 1). \(category.title)")
                } icon: {
                    Image(nsImage: menuDot(for: category))
                }
            }
        }
    }

    private static func isShaderFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".fs") || lower.hasSuffix(".glsl") || lower.hasSuffix(".metal")
            || lower.hasSuffix(".frag") || lower.hasSuffix(".vert") || lower.hasSuffix(".vs")
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "output": "Output Window / Display"
        case "camera-in": "Camera In (MacBook)"
        case "syphon-in": "Syphon In"
        case "syphon-out": "Syphon Out"
        case "ndi-in": "NDI In"
        case "ndi-out": "NDI Out"
        case "osc-out": "OSC Out (UDP)"
        case "midi-out": "MIDI Out (CoreMIDI)"
        case "dmx": "DMX / Art-Net Out (UDP)"
        case "app": "Window Capture…"
        case "web": "Web / WebGL Browser"
        case "vision": "Vision Optical-Flow Tracker"
        case "vision-pose": "Vision Hand / Pose / Face Landmarks"
        case "mlx": "MLX Local AI (Matte / Saliency / Upscale / VLM)"
        case "agent": "Local AI Agent (Trigger + Role + Moodboard)"
        case "monitor": "Monitor (Universal Data Probe)"
        case "spread": "1D Spread (vvvv)"
        case "data-table": "CSV / JSON Table"
        case "http": "HTTP JSON Request"
        case "document": "Open Document (.txt / .md / .pdf)…"
        case "clock": "Beat Clock"
        case "time": "Time (Master)"
        case "value": "Value"
        case "random": "Random"
        case "lfo": "LFO Generator"
        case "sequencer": "Step Sequencer (8)"
        case "math": "Math"
        case "map": "Map (Remap Range)"
        case "counter": "Counter (Trigger / Wrap / Reset)"
        case "compare": "Compare (A vs B)"
        case "gate": "Gate (Route / Pass)"
        case "sample-hold": "Sample & Hold"
        case "delay": "Delay (N-Frame Ring)"
        case "smooth": "Smoother"
        case "trigger": "Threshold Trigger"
        case "envelope": "Envelope Follower"
        case "pd": "Pd Patch (.pd)"
        case "audio": "Open Audio File…"
        case "audio-bands": "Audio Bands + Beat (vDSP FFT)"
        case "shape3d": "Shape 3D"
        case "text3d": "Text 3D (Extruded)"
        case "displace3d": "Displace 3D (Noise / Map / Audio)"
        case "trail3d": "Trail / Tube 3D (Ribbon / Sweep)"
        case "raymarch": "Raymarch SDF (Depth-Mixed)"
        case "merge3d": "Merge 3D (Combine Geo)"
        case "clone": "Clone (GPU Instance)"
        case "array3d": "Array 3D"
        case "particles3d": "Particles 3D (GPU Sim)"
        case "pointmat": "Point Material (Points / Sprites)"
        case "cam3d": "Camera 3D (Perspective / Ortho)"
        case "light3d": "Light 3D (Dir / Point / Spot)"
        case "env3d": "Environment (HDRI / Skybox)"
        case "mat3d": "Material PBR (Satin)"
        case "render3d": "Render 3D (Satin PBR + AOV)"
        case "pass3d": "Pass 3D (AOV)"
        case "splat": "Gaussian Splat"
        case "draft": "Draft (Hidden-Line / CAD)"
        case "stage": "Stage (Venue & Projectors)"
        case "surface": "Projection Surface"
        case "model": "Open 3D Model (.usd/.obj/.gltf/.ply/.stl/.3dm/.step/.iges)…"
        case "shape2d": "Shape 2D"
        case "color": "Color"
        case "mask": "Mask"
        case "noise": "Noise (1D / 2D)"
        case "ramp": "Ramp (Gradient / LUT)"
        case "feedback": "Feedback (Trails / Echo)"
        case "transform": "Transform 2D (Tile / Mirror / Clamp)"
        case "level": "Level (Linear HDR Grade)"
        case "blur": "Blur (MPS Gaussian)"
        case "displace": "Displace (UV Warp / Map)"
        case "edge": "Edge (MPS Sobel)"
        case "outline": "Outline (Jump Flood / Toon)"
        case "key": "Key (Chroma / Luma)"
        case "lut": "LUT (.cube 3D)"
        case "shader-fs": "New ISF Shader (.fs)"
        case "shader-glsl": "New GLSL Shader (.glsl)"
        case "shader-metal": "New Metal Shader (.metal)"
        case "shader-file": "Open Shader File…"
        case "media": "Open Video / Image…"
        case "blend": "Blend"
        case "mix": "Mix Node"
        case "switch": "Switch (8-Input Router)"
        case "cue": "Cue Stack"
        case "timeline": "Timeline"
        default: kind.capitalized
        }
    }
}

@MainActor
private final class MenuDotCache {
    private var cache: [String: NSImage] = [:]

    func dot(hex: String, color: NSColor) -> NSImage {
        if let existing = cache[hex] { return existing }
        let size = NSSize(width: 10, height: 10)
        let img = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        img.isTemplate = false
        cache[hex] = img
        return img
    }
}

/// Right-hand live preview and compiler error inspector for the Patchbay inline `</>` editor.
private struct InlineEditorPreviewPane: View {
    let nodeName: String
    let live: CardLiveState
    let errorText: String?
    let isCompiling: Bool
    let ui: UIColors
    let onJumpToError: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("LIVE PREVIEW")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(ui.dim)
                Spacer()
                if let _ = errorText {
                    CompactLabel(title: "Compile Error", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.statusDanger)
                        .help("Compile Error")
                } else if isCompiling {
                    Text("Compiling…")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(ui.secondaryAccent)
                } else {
                    CompactLabel(title: "Live OK", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ui.statusSuccess)
                        .help("Shader compiled cleanly")
                }
            }

            ZStack {
                Rectangle().fill(Color.black)
                if let img = live.preview {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else if let summary = live.dataSummary ?? live.scalarValue.map({ String(format: "%.3f", $0) }) {
                    VStack(spacing: 4) {
                        Text(nodeName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ui.dim)
                        Text(summary)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(ui.catAudio)
                    }
                } else {
                    Text("Waiting for frame…")
                        .font(.system(size: 11))
                        .foregroundStyle(ui.dim)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(errorText != nil ? ui.statusDanger.opacity(0.8) : ui.line, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("DIAGNOSTICS")
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(ui.dim)
                if let errorText {
                    let hasLine = CodeEditor.errorLine(errorText) != nil
                    Button(action: onJumpToError) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(errorText)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(.sRGB, red: 1.0, green: 0.45, blue: 0.45))
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(hasLine ? "Click to jump to error line · keeping last valid frame" : "Keeping last valid frame until fixed")
                                .font(.system(size: 9.5))
                                .foregroundStyle(ui.dim)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.sRGB, red: 0.22, green: 0.06, blue: 0.06, opacity: 0.65), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.statusDanger.opacity(0.75), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 6) {
                        Circle().fill(ui.statusSuccess).frame(width: 6, height: 6)
                        Text("No errors — edits stream live to preview as you type.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(ui.dim)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ui.chassis, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                }
            }

            Spacer(minLength: 0)
        }
    }
}

/// Native syntax-highlighted code editor with line numbers and error-line highlight for Patchbay `</>`.
private struct InlineSourceCodeView: NSViewRepresentable {
    @Binding var text: String
    let palette: Theme.Palette
    let errorText: String?
    let jumpTarget: (line: Int, nonce: Int)?
    let isShaderSource: Bool
    let onTextChanged: (String) -> Void
    let onSaveShortcut: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let textView = CodeTextView(frame: .zero)
        let ruler = LineNumberRuler(scrollView: scroll, orientation: .verticalRuler)

        let bg = Self.nsColor(palette.chassis)
        let fg = Self.nsColor(palette.text)
        let dim = Self.nsColor(palette.dim)
        ruler.colors = (dim, bg)

        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textColor = fg
        textView.insertionPointColor = fg
        textView.backgroundColor = bg
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        textView.delegate = context.coordinator
        textView.onSave = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSaveShortcut()
        }

        scroll.documentView = textView
        scroll.hasVerticalRuler = true
        scroll.verticalRulerView = ruler
        scroll.rulersVisible = true
        ruler.clientView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = bg
        scroll.automaticallyAdjustsContentInsets = false

        context.coordinator.textView = textView
        context.coordinator.ruler = ruler
        context.coordinator.applyHighlighting(errorText: errorText, palette: palette, highlightSyntax: isShaderSource)
        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        let bg = Self.nsColor(palette.chassis)
        let fg = Self.nsColor(palette.text)
        let dim = Self.nsColor(palette.dim)
        textView.backgroundColor = bg
        textView.textColor = fg
        textView.insertionPointColor = fg
        scroll.backgroundColor = bg
        context.coordinator.ruler?.colors = (dim, bg)

        if textView.string != text {
            let sel = textView.selectedRange()
            textView.string = text
            let clamped = NSRange(location: min(sel.location, (text as NSString).length), length: 0)
            textView.setSelectedRange(clamped)
            context.coordinator.applyHighlighting(errorText: errorText, palette: palette, highlightSyntax: isShaderSource)
        } else if context.coordinator.lastErrorText != errorText {
            context.coordinator.applyHighlighting(errorText: errorText, palette: palette, highlightSyntax: isShaderSource)
        }

        if let jumpTarget, jumpTarget.nonce != context.coordinator.lastJumpNonce {
            context.coordinator.lastJumpNonce = jumpTarget.nonce
            context.coordinator.jump(toLine: jumpTarget.line)
        }
    }

    private static func nsColor(_ c: KramaCore.RGBColor) -> NSColor {
        NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InlineSourceCodeView
        weak var textView: CodeTextView?
        weak var ruler: LineNumberRuler?
        var lastErrorText: String?
        var lastJumpNonce = -1
        private let highlighter = try? GLSLHighlighter()

        init(_ parent: InlineSourceCodeView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            let updated = textView.string
            parent.text = updated
            applyHighlighting(errorText: parent.errorText, palette: parent.palette, highlightSyntax: parent.isShaderSource)
            ruler?.needsDisplay = true
            parent.onTextChanged(updated)
        }

        func applyHighlighting(errorText: String?, palette: Theme.Palette, highlightSyntax: Bool) {
            lastErrorText = errorText
            guard let textView, let layout = textView.layoutManager else { return }
            let ns = textView.string as NSString
            let all = NSRange(location: 0, length: ns.length)
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)

            if highlightSyntax {
                let colors = CodeEditor.palette(dark: palette.isDark)
                for span in highlighter?.spans(textView.string) ?? [] {
                    if let c = colors[span.kind] {
                        layout.addTemporaryAttribute(.foregroundColor, value: c, forCharacterRange: span.range)
                    }
                }
            }
            if let n = errorText.flatMap(CodeEditor.errorLine), n >= 1 {
                var start = 0, line = 1
                while line < n, start < ns.length {
                    start = NSMaxRange(ns.lineRange(for: NSRange(location: start, length: 0)))
                    line += 1
                }
                if line == n, start <= ns.length {
                    let range = ns.lineRange(for: NSRange(location: min(start, ns.length), length: 0))
                    layout.addTemporaryAttribute(.backgroundColor, value: NSColor.systemRed.withAlphaComponent(0.3), forCharacterRange: range)
                }
            }
        }

        func jump(toLine n: Int) {
            guard let textView, n >= 1 else { return }
            let ns = textView.string as NSString
            var start = 0, line = 1
            while line < n, start < ns.length {
                start = NSMaxRange(ns.lineRange(for: NSRange(location: start, length: 0)))
                line += 1
            }
            guard start <= ns.length else { return }
            let range = NSRange(location: min(start, ns.length), length: 0)
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
            textView.window?.makeFirstResponder(textView)
        }
    }
}

/// Isolated per-card live thumbnail & readout view so thumbnail updates never invalidate neighboring cards.
private struct CardPreviewBodyView: View {
    let card: PatchbayModel.NodeCard
    let live: CardLiveState
    let ui: UIColors

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if card.kind == "monitor" || card.kind == "agent" {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(live.monitorHeader ?? (card.kind == "agent" ? "AI · IDLE" : "MON · IDLE"))
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(card.kind == "agent" ? ui.catCode : ui.accent)
                        .lineLimit(1)
                    ForEach(Array(live.monitorLines.prefix(4).enumerated()), id: \.offset) { idx, line in
                        Text(line)
                            .font(.system(size: 8.5, weight: idx == 0 ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(idx == 0 ? ui.text : ui.dim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .frame(width: PatchbayModel.nodeWidth - 2, height: PatchbayModel.previewHeight, alignment: .topLeading)
                .background(ui.chassis)
            } else if let img = live.preview {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: PatchbayModel.nodeWidth - 2, height: PatchbayModel.previewHeight)
                    .clipped()
                    .opacity(card.bypassed ? 0.38 : 1.0)
            } else {
                Rectangle().fill(ui.chassis)
                    .frame(width: PatchbayModel.nodeWidth - 2, height: PatchbayModel.previewHeight)
            }

            if card.bypassed || card.frozen {
                Text(card.bypassed ? "BYPASSED" : "FROZEN")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(card.bypassed ? ui.statusWarning : ui.catVideo)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(ui.chassis.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                    .padding(5)
            } else if card.kind != "monitor", card.kind != "agent", let summary = live.dataSummary ?? live.scalarValue.map({ String(format: "%.3f", $0) }) {
                Text(summary)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ui.catAudio)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(ui.chassis.opacity(0.82), in: RoundedRectangle(cornerRadius: 3))
                    .padding(5)
            }

            if !card.externalMods.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text("MOD: \(card.externalMods.joined(separator: ", "))")
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ui.secondaryAccent)
                            .lineLimit(1)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(ui.chassis.opacity(0.86), in: RoundedRectangle(cornerRadius: 3))
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.secondaryAccent.opacity(0.55), lineWidth: 0.75))
                    }
                }
                .padding(5)
            }
        }
    }
}

private struct ScopeTraceCardView: View {
    let name: String
    let live: CardLiveState
    let ui: UIColors

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(ui.text)
                Spacer()
                if let v = live.scalarValue {
                    Text(String(format: "%.2f", v)).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(ui.catAudio)
                }
            }
            Canvas { ctx, sz in
                var path = Path()
                let samples = live.sparkline
                guard samples.count >= 2 else { return }
                for (i, s) in samples.enumerated() {
                    let x = CGFloat(i) / CGFloat(samples.count - 1) * sz.width
                    let y = sz.height - CGFloat(min(max(s, 0), 1)) * sz.height
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(path, with: .color(ui.catAudio), lineWidth: 1.5)
            }
            .frame(width: 150, height: 64)
            .background(ui.chassis, in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ui.line, lineWidth: 1))
        }
        .padding(6)
        .background(ui.raised, in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Layer 3 — Glass overlay displaying nodes pinned across lens switches (`Phase 7.5`).
struct PinnedGlassView: View {
    @Bindable var model: PatchbayModel
    private var ui: UIColors { model.ui }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(model.pinnedCards) { card in
                PinnedCardBodyView(card: card, live: model.liveState(for: card.id), ui: ui) {
                    model.onTogglePin?(card.id)
                } onSelect: {
                    model.onSelectNode?(card.id)
                }
            }
        }
        .padding(4)
        .environment(\.ui, ui)
    }
}

private struct PinnedCardBodyView: View {
    let card: PatchbayModel.PinnedCard
    let live: CardLiveState
    let ui: UIColors
    let onUnpin: () -> Void
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(ui.patchbayCategoryColor(forKind: card.kind)).frame(width: 6, height: 6)
                Text("GLASS · \(card.name)")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(ui.text)
                    .lineLimit(1)
                Spacer()
                Button(action: onUnpin) {
                    Image(systemName: "pin.slash").font(.system(size: 9.5)).foregroundStyle(ui.dim)
                }
                .buttonStyle(.plain)
                .help("Unpin from Glass")
            }
            if let img = live.preview {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(height: 84)
                    .clipped()
                    .overlay(Rectangle().stroke(ui.line, lineWidth: 0.5))
            }
            if let readout = live.readout {
                Text(readout).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(ui.catAudio)
            }
        }
        .padding(6)
        .background(ui.raised.opacity(0.90), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.secondaryAccent.opacity(0.75), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}
