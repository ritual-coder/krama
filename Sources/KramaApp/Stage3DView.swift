import AppKit
import KramaCore
import KramaRender
import KramaWeb
import Metal
import QuartzCore
import SwiftUI

/// Observable view model for the dedicated Phase 9 **3D Stage** lens (`KramaLens.stage3d`).
@MainActor @Observable
final class Stage3DModel {
    enum Tool: String, CaseIterable, Identifiable {
        case select, move, rotate, scale, orbit, pan
        var id: Self { self }
        var title: String {
            switch self {
            case .select: "Select"
            case .move: "Move"
            case .rotate: "Rotate"
            case .scale: "Scale"
            case .orbit: "Orbit"
            case .pan: "Pan"
            }
        }
        var icon: String {
            switch self {
            case .select: "cursorarrow"
            case .move: "arrow.up.and.down.and.arrow.left.and.right"
            case .rotate: "arrow.triangle.2.circlepath"
            case .scale: "arrow.up.left.and.arrow.down.right"
            case .orbit: "rotate.3d"
            case .pan: "hand.draw"
            }
        }
        var help: String {
            switch self {
            case .select: "Select / Marquee Drag Rect (V)"
            case .move: "Move Object(s) — Drag RGB Axis or Model (W)"
            case .rotate: "Rotate Object(s) — Drag RGB Ring or Model (E)"
            case .scale: "Scale Object(s) — Drag RGB Axis or Model (T)"
            case .orbit: "Orbit / Rotate Camera (R)"
            case .pan: "Pan Camera (H)"
            }
        }
        var gizmoMode: Stage3DGizmoMode {
            switch self {
            case .move: .move
            case .rotate: .rotate
            case .scale: .scale
            default: .none
            }
        }
    }

    struct ModelItem: Identifiable, Equatable {
        enum ItemKind: String, Equatable {
            case model, camera, light
        }

        let id: NodeID
        var itemKind: ItemKind = .model
        var iconName: String = "cube"
        var name: String
        var formatLabel: String
        var subtitle: String = ""
        var triangleCount: Int
        var vertexCount: Int
        var wiredChannels: [String]
        var layerNames: [String] = []
        var hidden: Bool = false
        var selected: Bool
        var primary: Bool
    }

    struct CameraOption: Identifiable, Equatable {
        let id: NodeID
        var name: String
        var detail: String
    }

    var models: [ModelItem] = []
    var cameraOptions: [CameraOption] = []
    /// `nil` = built-in free Stage orbit camera; non-nil = looking directly through that `Camera3DNode`.
    var activeViewportCameraID: NodeID? = nil
    var activeModelID: NodeID?
    var selectedModelIDs: Set<NodeID> = []
    var hiddenModelIDs: Set<NodeID> = []
    var outlinerQuery: String = ""
    var fourView: Bool = false {
        didSet { onFourViewChanged?(); onLayoutChanged?() }
    }
    var commandText: String = ""
    var commandStatus: String = ""
    var tool: Tool = .select {
        didSet { onToolChanged?() }
    }
    var activeGizmoAxis: Stage3DGizmoAxis?
    var hoveredGizmoAxis: Stage3DGizmoAxis?
    var satinShadows: Bool = true
    var satinIBL: Bool = true
    var satinFloor: Bool = true
    var satinBloom: Bool = true
    var satinSSAO: Bool = false
    var satinDoF: Bool = false
    var satinSkybox: Bool = false
    var tonemapMode: String = "ACES"
    var satinIBLReady: Bool = false
    var renderPass: String = "lit"
    var showGrid: Bool = true
    var showAxes: Bool = true
    var backgroundHex: String = "#12151C"
    var yaw: Double = 25
    var pitch: Double = 18
    var distance: Double = 3.2
    var turntable: Bool = false
    var showOutliner: Bool = true {
        didSet { onLayoutChanged?() }
    }
    var ui = UIColors(KramaConfig().terminal)

    @ObservationIgnored var onSelectModel: ((NodeID, Bool) -> Void)?
    /// Picks a model at normalized point (`0...1`, top-left). Returns `true` when a model was hit.
    @ObservationIgnored var onPickAtPoint: ((CGPoint, Bool, Bool) -> Bool)?
    @ObservationIgnored var onMarqueeSelect: ((CGRect, Bool) -> Void)?
    @ObservationIgnored var onClearSelection: (() -> Void)?
    @ObservationIgnored var onSelectAll: (() -> Void)?
    @ObservationIgnored var onHoverGizmo: ((CGPoint?) -> Void)?
    @ObservationIgnored var onBeginTransformDrag: ((CGPoint, Bool) -> Stage3DGizmoAxis?)?
    @ObservationIgnored var onTransformDrag: ((Stage3DGizmoAxis, CGPoint, Double, Double, CGSize) -> Void)?
    @ObservationIgnored var onEndTransformDrag: (() -> Void)?
    @ObservationIgnored var onToolChanged: (() -> Void)?
    @ObservationIgnored var onOpenModelFile: (() -> Void)?
    @ObservationIgnored var onDropModelFiles: (([URL]) -> Bool)?
    @ObservationIgnored var onOrbit: ((Double, Double) -> Void)?
    @ObservationIgnored var onPan: ((Double, Double) -> Void)?
    @ObservationIgnored var onZoom: ((Double) -> Void)?
    @ObservationIgnored var onFrameSelection: (() -> Void)?
    @ObservationIgnored var onCameraPreset: ((Model3DNode.CameraPreset) -> Void)?
    @ObservationIgnored var onSelectViewportCamera: ((NodeID?) -> Void)?
    @ObservationIgnored var onToggleTurntable: (() -> Void)?
    @ObservationIgnored var onOpenStageSettings: (() -> Void)?
    @ObservationIgnored var onFocusViewport: (() -> Void)?
    @ObservationIgnored var onLayoutChanged: (() -> Void)?
    @ObservationIgnored var onToggleVisibility: ((NodeID) -> Void)?
    @ObservationIgnored var onDeleteModels: (([NodeID]) -> Void)?
    @ObservationIgnored var onToggleSatinShadows: (() -> Void)?
    @ObservationIgnored var onToggleSatinIBL: (() -> Void)?
    @ObservationIgnored var onToggleSatinFloor: (() -> Void)?
    @ObservationIgnored var onToggleSatinBloom: (() -> Void)?
    @ObservationIgnored var onToggleSatinSSAO: (() -> Void)?
    @ObservationIgnored var onToggleSatinDoF: (() -> Void)?
    @ObservationIgnored var onToggleSatinSkybox: (() -> Void)?
    @ObservationIgnored var onSetTonemapMode: ((String) -> Void)?
    @ObservationIgnored var onFourViewChanged: (() -> Void)?
    @ObservationIgnored var onRunCommand: ((String) -> String)?
    @ObservationIgnored var onAddSpatialNode: ((String) -> Void)?

    @discardableResult
    func deleteSelection() -> Bool {
        let ids = !selectedModelIDs.isEmpty
            ? Array(selectedModelIDs)
            : (activeModelID.map { [$0] } ?? [])
        guard !ids.isEmpty else { return false }
        onDeleteModels?(ids)
        return true
    }
}

/// Live GPU Metal viewport backing the dedicated 3D Stage lens (zero CPU readback),
/// supporting click pick, marquee multi-select drag rectangle, orbit, pan, and zoom.
@MainActor
final class Stage3DCanvasView: NSView {
    private enum DragMode {
        case none
        case marquee(start: NSPoint, additive: Bool, moved: Bool)
        case transform(axis: Stage3DGizmoAxis, last: NSPoint)
        case orbit(start: NSPoint, last: NSPoint, moved: Bool, allowClickPick: Bool, additive: Bool)
        case pan(start: NSPoint, last: NSPoint, moved: Bool, allowClickPick: Bool, additive: Bool)
    }

    private let model: Stage3DModel
    private let metalLayer = CAMetalLayer()
    private let marqueeLayer = CAShapeLayer()
    private var displayLink: CAMetalDisplayLink?
    private var dragMode: DragMode = .none
    private var spacePressed = false

    /// Called by `CAMetalDisplayLink` on display VSync (up to 120 Hz ProMotion) when the 3D Stage is visible.
    var onDrawDrawable: ((CAMetalDrawable) -> Void)?

    init(model: Stage3DModel) {
        self.model = model
        super.init(frame: .zero)
        metalLayer.pixelFormat = RenderContext.pixelFormat
        metalLayer.framebufferOnly = false
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        wantsLayer = true

        marqueeLayer.isHidden = true
        marqueeLayer.lineWidth = 1.25
        marqueeLayer.lineDashPattern = [5, 3]
        metalLayer.addSublayer(marqueeLayer)

        registerForDraggedTypes(WebPaneView.acceptedFileDragTypes)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    var viewportPixelSize: (width: Int, height: Int) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        return (
            width: max(64, Int((bounds.width * scale).rounded())),
            height: max(64, Int((bounds.height * scale).rounded()))
        )
    }

    var viewportAspect: Float {
        Float(max(bounds.width, 1)) / Float(max(bounds.height, 1))
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        marqueeLayer.frame = bounds
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    /// Starts or pauses the VSync-locked `CAMetalDisplayLink` (zero Timer drift, zero `nextDrawable()` blocking).
    func setDisplayLinkActive(_ active: Bool, context: RenderContext) {
        if metalLayer.device == nil { metalLayer.device = context.device }
        if active {
            if displayLink == nil {
                let link = CAMetalDisplayLink(metalLayer: metalLayer)
                link.delegate = self
                link.preferredFrameLatency = 1
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            displayLink?.isPaused = false
        } else {
            displayLink?.isPaused = true
        }
    }

    func presentDrawable(_ drawable: CAMetalDrawable, context: RenderContext, encode: (MTLCommandBuffer) -> MTLTexture?, backgroundHex: String) {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, bounds.width >= 8, bounds.height >= 8 else { return }
        if metalLayer.device == nil { metalLayer.device = context.device }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let targetSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != targetSize {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = targetSize
        }
        guard let cmd = context.queue.makeCommandBuffer() else { return }
        if let texture = encode(cmd) {
            context.copyTexture(texture, into: drawable.texture, on: cmd)
        } else {
            let bg = KramaCore.RGBColor(hex: backgroundHex) ?? KramaCore.RGBColor(r: 0.07, g: 0.08, b: 0.11)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1)
            if let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
                enc.endEncoding()
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }

    override var acceptsFirstResponder: Bool { !isHidden && !isHiddenOrHasHiddenAncestor }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        guard model.tool.gizmoMode != .none else { return }
        let pt = convert(event.locationInWindow, from: nil)
        model.onHoverGizmo?(normalizedPoint(from: pt))
    }

    override func mouseExited(with event: NSEvent) {
        if model.hoveredGizmoAxis != nil {
            model.onHoverGizmo?(nil)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    private func normalizedPoint(from local: NSPoint) -> CGPoint {
        let w = max(bounds.width, 1)
        let h = max(bounds.height, 1)
        return CGPoint(x: local.x / w, y: 1.0 - (local.y / h))
    }

    private func normalizedRect(from a: NSPoint, to b: NSPoint) -> CGRect {
        let p0 = normalizedPoint(from: a)
        let p1 = normalizedPoint(from: b)
        return CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y), width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
    }

    private func updateMarqueeOverlay(from a: NSPoint, to b: NSPoint) {
        let rect = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        let accent = NSColor(model.ui.accent)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.strokeColor = accent.withAlphaComponent(0.92).cgColor
        marqueeLayer.fillColor = accent.withAlphaComponent(0.16).cgColor
        marqueeLayer.path = CGPath(rect: rect, transform: nil)
        marqueeLayer.isHidden = false
        CATransaction.commit()
    }

    private func hideMarqueeOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = true
        marqueeLayer.path = nil
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags
        if spacePressed || (flags.contains(.option) && flags.contains(.shift)) {
            dragMode = .pan(start: pt, last: pt, moved: true, allowClickPick: false, additive: false)
            return
        }
        if flags.contains(.option) {
            dragMode = .orbit(start: pt, last: pt, moved: true, allowClickPick: false, additive: false)
            return
        }
        let additive = flags.contains(.shift) || flags.contains(.command)
        switch model.tool {
        case .pan:
            dragMode = .pan(start: pt, last: pt, moved: false, allowClickPick: true, additive: additive)
        case .orbit:
            dragMode = .orbit(start: pt, last: pt, moved: false, allowClickPick: true, additive: additive)
        case .move, .rotate, .scale:
            let normPt = normalizedPoint(from: pt)
            if let axis = model.onBeginTransformDrag?(normPt, additive) {
                dragMode = .transform(axis: axis, last: pt)
            } else if additive, model.onPickAtPoint?(normPt, true, false) == true {
                dragMode = .none
            } else {
                dragMode = .marquee(start: pt, additive: additive, moved: false)
            }
        case .select:
            // Select immediately on mouseDown when clicking directly on a 3D model so trackpad/mouse
            // micro-movement can never eat the click; dragging from empty space starts a marquee box.
            let normPt = normalizedPoint(from: pt)
            if model.onPickAtPoint?(normPt, additive, false) == true {
                dragMode = .none
            } else {
                dragMode = .marquee(start: pt, additive: additive, moved: false)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .orbit(let start, let prev, let moved, let allowClickPick, let additive):
            let dragged = moved || hypot(pt.x - start.x, pt.y - start.y) >= 2.5
            let dx = Double(pt.x - prev.x)
            let dy = Double(prev.y - pt.y)
            dragMode = .orbit(start: start, last: pt, moved: dragged, allowClickPick: allowClickPick, additive: additive)
            if dragged || !allowClickPick {
                model.onOrbit?(dx * 0.45, dy * 0.45)
            }
        case .pan(let start, let prev, let moved, let allowClickPick, let additive):
            let dragged = moved || hypot(pt.x - start.x, pt.y - start.y) >= 2.5
            let dx = Double(pt.x - prev.x)
            let dy = Double(prev.y - pt.y)
            dragMode = .pan(start: start, last: pt, moved: dragged, allowClickPick: allowClickPick, additive: additive)
            if dragged || !allowClickPick {
                model.onPan?(dx, dy)
            }
        case .transform(let axis, let prev):
            let dx = Double(pt.x - prev.x)
            let dy = Double(prev.y - pt.y)  // y down to match screen projection
            dragMode = .transform(axis: axis, last: pt)
            model.onTransformDrag?(axis, normalizedPoint(from: pt), dx, dy, bounds.size)
        case .marquee(let start, let additive, let moved):
            let dragged = moved || hypot(pt.x - start.x, pt.y - start.y) >= 5.0
            dragMode = .marquee(start: start, additive: additive, moved: dragged)
            if dragged {
                updateMarqueeOverlay(from: start, to: pt)
                model.onMarqueeSelect?(normalizedRect(from: start, to: pt), additive)
            }
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .marquee(let start, let additive, let moved):
            hideMarqueeOverlay()
            if moved {
                model.onMarqueeSelect?(normalizedRect(from: start, to: pt), additive)
            } else {
                _ = model.onPickAtPoint?(normalizedPoint(from: pt), additive, true)
            }
        case .orbit(_, _, let moved, let allowClickPick, let additive),
             .pan(_, _, let moved, let allowClickPick, let additive):
            if allowClickPick && !moved {
                // Tap a model to select it even in Orbit/Pan tool, without clearing selection on empty-space taps.
                _ = model.onPickAtPoint?(normalizedPoint(from: pt), additive, false)
            }
        case .transform:
            model.onEndTransformDrag?()
        default:
            break
        }
        dragMode = .none
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        dragMode = event.modifierFlags.contains(.shift)
            ? .pan(start: pt, last: pt, moved: true, allowClickPick: false, additive: false)
            : .orbit(start: pt, last: pt, moved: true, allowClickPick: false, additive: false)
    }

    override func rightMouseDragged(with event: NSEvent) {
        if event.modifierFlags.contains(.shift), case .orbit(let start, let prev, _, _, _) = dragMode {
            dragMode = .pan(start: start, last: prev, moved: true, allowClickPick: false, additive: false)
        } else if !event.modifierFlags.contains(.shift), case .pan(let start, let prev, _, _, _) = dragMode {
            dragMode = .orbit(start: start, last: prev, moved: true, allowClickPick: false, additive: false)
        }
        mouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        dragMode = .none
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        dragMode = .pan(start: pt, last: pt, moved: true, allowClickPick: false, additive: false)
    }

    override func otherMouseDragged(with event: NSEvent) {
        mouseDragged(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        dragMode = .none
    }

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags
        if flags.contains(.shift) {
            let scale = event.hasPreciseScrollingDeltas ? 1.15 : 18.0
            model.onPan?(Double(event.scrollingDeltaX) * scale, -Double(event.scrollingDeltaY) * scale)
            return
        }
        if flags.contains(.option) {
            let scale = event.hasPreciseScrollingDeltas ? 0.55 : 8.0
            model.onOrbit?(Double(event.scrollingDeltaX) * scale, -Double(event.scrollingDeltaY) * scale)
            return
        }
        let rawY = Double(event.scrollingDeltaY)
        guard abs(rawY) > 0.0001 else { return }
        let delta: Double
        if event.hasPreciseScrollingDeltas {
            delta = min(max(rawY * 0.014, -0.25), 0.25)
        } else {
            let step = max(abs(rawY) * 0.12, 0.06)
            delta = rawY > 0 ? step : -step
        }
        model.onZoom?(-delta)
    }

    override func magnify(with event: NSEvent) {
        model.onZoom?(-Double(event.magnification) * 2.2)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 {  // Spacebar temporary Pan
            spacePressed = true
            return
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
            model.onSelectAll?()
            return
        }
        if event.keyCode == 53 {  // Escape
            model.onClearSelection?()
            return
        }
        if (event.keyCode == 51 || event.keyCode == 117),
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           model.deleteSelection() {
            return
        }
        if flags.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "v": model.tool = .select; return
            case "w": model.tool = .move; return
            case "e": model.tool = .rotate; return
            case "t": model.tool = .scale; return
            case "r": model.tool = .orbit; return
            case "h": model.tool = .pan; return
            case "f": model.onFrameSelection?(); return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spacePressed = false
            return
        }
        super.keyUp(with: event)
    }

    private func droppedModelFiles(_ info: NSDraggingInfo) -> [URL] {
        WebPaneView.droppedFileURLs(from: info)
            .filter { Model3DNode.supportedExtensions.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedModelFiles(sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedModelFiles(sender).isEmpty ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !droppedModelFiles(sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedModelFiles(sender)
        guard !files.isEmpty else { return false }
        return model.onDropModelFiles?(files) ?? false
    }
}

extension Stage3DCanvasView: @preconcurrency CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        onDrawDrawable?(update.drawable)
    }
}

/// Full-window 3D Stage lens container pairing the live Metal viewport with top bar, outliner,
/// and empty-stage drop prompt so viewport picking/marquee/orbit/pan/zoom/drop are never blocked.
@MainActor
final class Stage3DContainerView: NSView {
    let model: Stage3DModel
    let viewport: Stage3DCanvasView
    private let topBarHost: NSHostingView<Stage3DTopBar>
    private let quadOverlayHost: NSHostingView<Stage3DQuadOverlay>
    private let outlinerHost: NSHostingView<Stage3DOutlinerView>
    private let commandBarHost: NSHostingView<Stage3DCommandBar>
    private let emptyHost: NSHostingView<Stage3DEmptyView>

    init(model: Stage3DModel) {
        self.model = model
        self.viewport = Stage3DCanvasView(model: model)
        self.topBarHost = NSHostingView(rootView: Stage3DTopBar(model: model))
        self.quadOverlayHost = NSHostingView(rootView: Stage3DQuadOverlay(model: model))
        self.outlinerHost = NSHostingView(rootView: Stage3DOutlinerView(model: model))
        self.commandBarHost = NSHostingView(rootView: Stage3DCommandBar(model: model))
        self.emptyHost = NSHostingView(rootView: Stage3DEmptyView(model: model))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        for host in [topBarHost, quadOverlayHost, outlinerHost, commandBarHost, emptyHost] as [NSView] {
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
        }
        addSubview(viewport)
        addSubview(quadOverlayHost)
        addSubview(outlinerHost)
        addSubview(emptyHost)
        addSubview(commandBarHost)
        addSubview(topBarHost)

        model.onLayoutChanged = { [weak self] in
            self?.needsLayout = true
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { !isHidden && !isHiddenOrHasHiddenAncestor && bounds.width > 0 && bounds.height > 0 }

    override func magnify(with event: NSEvent) {
        viewport.magnify(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        // `NSView.hitTest` expects coordinates in the receiver's superview (`self`), i.e. `local`.
        if !topBarHost.isHidden, topBarHost.frame.contains(local) {
            return topBarHost.hitTest(local) ?? topBarHost
        }
        if !commandBarHost.isHidden, commandBarHost.frame.contains(local) {
            return commandBarHost.hitTest(local) ?? commandBarHost
        }
        if !outlinerHost.isHidden, outlinerHost.frame.contains(local) {
            return outlinerHost.hitTest(local) ?? outlinerHost
        }
        if !emptyHost.isHidden, emptyHost.frame.contains(local) {
            return emptyHost.hitTest(local) ?? emptyHost
        }
        return viewport
    }

    override func layout() {
        super.layout()
        let barH: CGFloat = 34
        let cmdH: CGFloat = 28
        let hasModels = !model.models.isEmpty
        viewport.frame = NSRect(x: 0, y: cmdH, width: bounds.width, height: max(0, bounds.height - barH - cmdH))
        quadOverlayHost.frame = viewport.frame
        quadOverlayHost.isHidden = !model.fourView
        topBarHost.frame = NSRect(x: 0, y: max(0, bounds.height - barH), width: bounds.width, height: barH)
        commandBarHost.frame = NSRect(x: 0, y: 0, width: bounds.width, height: cmdH)

        let showOutliner = hasModels && model.showOutliner
        outlinerHost.isHidden = !showOutliner
        if showOutliner {
            let outW = min(238, max(176, bounds.width * 0.25))
            let maxH = max(80, bounds.height - barH - cmdH - 20)
            let desiredH = min(maxH, max(144, 92 + CGFloat(model.models.count) * 60))
            outlinerHost.frame = NSRect(x: 10, y: max(cmdH + 10, bounds.height - barH - 10 - desiredH), width: outW, height: desiredH)
        }

        emptyHost.isHidden = hasModels
        if !hasModels {
            let cardW: CGFloat = min(420, max(260, bounds.width - 40))
            let cardH: CGFloat = 204
            emptyHost.frame = NSRect(
                x: (bounds.width - cardW) * 0.5,
                y: max(cmdH + 16, cmdH + (bounds.height - barH - cmdH - cardH) * 0.5),
                width: cardW,
                height: cardH
            )
        }
    }
}

private struct Stage3DTopBar: View {
    @Bindable var model: Stage3DModel
    private var ui: UIColors { model.ui }

    private var activeModel: Stage3DModel.ModelItem? {
        model.models.first { $0.id == model.activeModelID } ?? model.models.first
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ui.catLiveIO)
                        Text("3D STAGE")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ui.text)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if model.selectedModelIDs.count > 1 {
                            Text("\(model.selectedModelIDs.count) sel")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ui.accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(ui.accent.opacity(0.16), in: Capsule())
                        } else if let active = activeModel, model.selectedModelIDs.contains(active.id) {
                            Text(active.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ui.accent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 88, alignment: .leading)
                        }
                    }

                    if !model.models.isEmpty {
                        Rectangle().fill(ui.line).frame(width: 1, height: 14)
                        HStack(spacing: 2.5) {
                            ForEach(Stage3DModel.Tool.allCases) { t in
                                let on = model.tool == t
                                Button {
                                    model.tool = t
                                    model.onFocusViewport?()
                                } label: {
                                    CompactLabel(title: t.title, systemImage: t.icon, iconFont: .system(size: 10))
                                        .font(.system(size: 10, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(on ? ui.accent : ui.dim)
                                        .padding(.horizontal, 5).padding(.vertical, 3.5)
                                        .background(on ? ui.accent.opacity(0.16) : ui.control, in: RoundedRectangle(cornerRadius: 4))
                                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(on ? ui.accent : ui.line, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help(t.help)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    // Center slot: Satin PBR (4× MSAA Linear HDR) + Jimenez Bloom + Tone Mapping
                    HStack(spacing: 4) {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 8.5, weight: .bold))
                            Text(model.satinSSAO ? "SATIN MRT" : "SATIN 4×")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(ui.secondaryAccent)
                        .padding(.horizontal, 6).padding(.vertical, 3.5)
                        .background(ui.secondaryAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4.5))
                        .overlay(RoundedRectangle(cornerRadius: 4.5).stroke(ui.secondaryAccent.opacity(0.55), lineWidth: 1))
                        .help(model.satinSSAO
                              ? "Satin PBR (1× MRT Linear HDR for SSAO + Jimenez Bloom)"
                              : "Satin PBR (4× MSAA Linear HDR rgba16Float + Jimenez Bloom)")

                        satinToggleChip(icon: "shadow", title: "Shadows", on: model.satinShadows, help: "Toggle real-time Satin directional shadows") {
                            model.onToggleSatinShadows?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "globe", title: "IBL", on: model.satinIBL, help: "Toggle studio/custom HDRI image-based lighting") {
                            model.onToggleSatinIBL?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "square.bottomhalf.filled", title: "Floor", on: model.satinFloor, help: "Toggle matte shadow-catching studio floor") {
                            model.onToggleSatinFloor?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "aqi.medium", title: "Bloom", on: model.satinBloom, help: "Toggle Jimenez physically-based HDR Bloom before tone mapping") {
                            model.onToggleSatinBloom?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "circle.lefthalf.filled", title: "SSAO", on: model.satinSSAO, help: "Toggle XeGTAO screen-space ambient occlusion (switches MSAA to 1× MRT)") {
                            model.onToggleSatinSSAO?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "camera.aperture", title: "DoF", on: model.satinDoF, help: "Toggle Bokeh depth of field") {
                            model.onToggleSatinDoF?()
                            model.onFocusViewport?()
                        }
                        satinToggleChip(icon: "sun.horizon.fill", title: "Sky", on: model.satinSkybox, help: "Toggle HDRI environment skybox dome") {
                            model.onToggleSatinSkybox?()
                            model.onFocusViewport?()
                        }

                        Menu {
                            ForEach(["ACES", "AgX", "None"], id: \.self) { mode in
                                Button {
                                    model.onSetTonemapMode?(mode)
                                    model.onFocusViewport?()
                                } label: {
                                    if model.tonemapMode.caseInsensitiveCompare(mode) == .orderedSame {
                                        Label(mode == "AgX" ? "AgX (Three.js)" : mode, systemImage: "checkmark")
                                    } else {
                                        Text(mode == "AgX" ? "AgX (Three.js)" : mode)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "slider.horizontal.below.square.and.square.filled")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(model.tonemapMode)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(ui.accent)
                            .padding(.horizontal, 6).padding(.vertical, 3.5)
                            .background(ui.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.accent.opacity(0.5), lineWidth: 1))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Final HDR tone mapping operator after Bloom (ACES, Three.js AgX, or None)")
                    }

                    Spacer(minLength: 4)

                    if !model.models.isEmpty {
                        HStack(spacing: 2.5) {
                            presetButton("Persp", .perspective)
                            presetButton("Front", .front)
                            presetButton("Top", .top)
                            presetButton("Right", .right)
                            presetButton("Iso", .iso)
                            Button {
                                model.onFrameSelection?()
                                model.onFocusViewport?()
                            } label: {
                                Text("Frame")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(ui.text)
                                    .padding(.horizontal, 5).padding(.vertical, 3.5)
                                    .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .help("Frame selected model(s) or whole scene (F)")

                            let activeCam = model.cameraOptions.first(where: { $0.id == model.activeViewportCameraID })
                            let camActive = activeCam != nil
                            let camTint = Color(red: 0.34, green: 0.84, blue: 0.98)
                            Menu {
                                Button {
                                    model.onSelectViewportCamera?(nil)
                                    model.onFocusViewport?()
                                } label: {
                                    if model.activeViewportCameraID == nil {
                                        Label("Stage Camera (Free)", systemImage: "checkmark")
                                    } else {
                                        Text("Stage Camera (Free)")
                                    }
                                }
                                if !model.cameraOptions.isEmpty {
                                    Divider()
                                    ForEach(model.cameraOptions) { cam in
                                        Button {
                                            model.onSelectViewportCamera?(cam.id)
                                            model.onFocusViewport?()
                                        } label: {
                                            if model.activeViewportCameraID == cam.id {
                                                Label("\(cam.name)  (\(cam.detail))", systemImage: "checkmark")
                                            } else {
                                                Text("\(cam.name)  (\(cam.detail))")
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button {
                                    model.onAddSpatialNode?("cam3d")
                                } label: {
                                    Label("New Camera 3D", systemImage: "plus")
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: camActive ? "video.fill" : "video")
                                        .font(.system(size: 9.5))
                                    Text(activeCam?.name ?? "Cam")
                                        .font(.system(size: 9.5, weight: camActive ? .semibold : .medium, design: .monospaced))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 7.5, weight: .semibold))
                                }
                                .foregroundStyle(camActive ? camTint : ui.text)
                                .padding(.horizontal, 5.5).padding(.vertical, 3.5)
                                .background((camActive ? camTint.opacity(0.16) : ui.control), in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(camActive ? camTint : ui.line, lineWidth: 1))
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize(horizontal: true, vertical: false)
                            .help("Choose viewport camera (Free Stage Camera or any Camera 3D node)")
                        }

                        Button {
                            model.onToggleTurntable?()
                        } label: {
                            CompactLabel(title: "Turntable", systemImage: "arrow.triangle.2.circlepath", iconFont: .system(size: 10))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(model.turntable ? ui.accent : ui.dim)
                                .padding(.horizontal, 5).padding(.vertical, 3.5)
                                .background((model.turntable ? ui.accent.opacity(0.16) : ui.control), in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.turntable ? ui.accent : ui.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("Toggle continuous turntable rotation")

                        Button {
                            model.fourView.toggle()
                            model.onFocusViewport?()
                        } label: {
                            CompactLabel(title: "4-View", systemImage: "square.grid.2x2", iconFont: .system(size: 10))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(model.fourView ? ui.accent : ui.dim)
                                .padding(.horizontal, 5).padding(.vertical, 3.5)
                                .background((model.fourView ? ui.accent.opacity(0.16) : ui.control), in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.fourView ? ui.accent : ui.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("Toggle Four-View split (Perspective, Top, Front, Right)")

                        Button {
                            model.showOutliner.toggle()
                        } label: {
                            CompactLabel(title: "Outliner", systemImage: "list.bullet.indent", iconFont: .system(size: 10))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(model.showOutliner ? ui.text : ui.dim)
                                .padding(.horizontal, 5).padding(.vertical, 3.5)
                                .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("Show or hide 3D scene outliner")
                    }

                    Button {
                        model.onOpenModelFile?()
                    } label: {
                        CompactLabel(title: "Open 3D…", systemImage: "plus", iconFont: .system(size: 10, weight: .semibold))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(ui.text)
                            .padding(.horizontal, 5).padding(.vertical, 3.5)
                            .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Open a 3D model (.usd, .usdz, .obj, .abc, .gltf, .glb, .ply, .stl)")

                    Button {
                        model.onOpenStageSettings?()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10))
                            Text(model.renderPass.uppercased())
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(ui.dim)
                        .padding(.horizontal, 5).padding(.vertical, 3.5)
                        .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Open Settings → 3D Stage (render pass, grid, axes, background)")
                }
                .padding(.horizontal, 8)
                .frame(minWidth: geo.size.width, minHeight: 34)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ui.panel.opacity(0.94))
        .overlay(alignment: .bottom) { Rectangle().fill(ui.line).frame(height: 1) }
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }

    private func satinToggleChip(icon: String, title: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .medium))
                Text(title)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(on ? ui.secondaryAccent : ui.faint)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(on ? ui.secondaryAccent.opacity(0.14) : ui.control, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(on ? ui.secondaryAccent.opacity(0.65) : ui.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func presetButton(_ title: String, _ preset: Model3DNode.CameraPreset) -> some View {
        Button {
            model.onCameraPreset?(preset)
            model.onFocusViewport?()
        } label: {
            Text(title)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(ui.dim)
                .padding(.horizontal, 5).padding(.vertical, 3.5)
                .background(ui.control, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("Snap camera to \(title) view")
    }
}

private struct Stage3DOutlinerView: View {
    @Bindable var model: Stage3DModel
    private var ui: UIColors { model.ui }

    private var filteredModels: [Stage3DModel.ModelItem] {
        let q = model.outlinerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.models }
        return model.models.filter { $0.name.lowercased().contains(q) || $0.formatLabel.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("SCENE OUTLINER")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ui.dim)
                Spacer()
                Text("\(model.selectedModelIDs.count)/\(model.models.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(model.selectedModelIDs.isEmpty ? ui.faint : ui.accent)
            }
            .padding(.horizontal, 10).padding(.top, 8)

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9.5))
                    .foregroundStyle(ui.faint)
                TextField("Filter scene…", text: $model.outlinerQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(ui.text)
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(ui.chassis.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ui.line, lineWidth: 1))
            .padding(.horizontal, 8)

            Rectangle().fill(ui.line).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(filteredModels) { item in
                        HStack(spacing: 4) {
                            Button {
                                model.onToggleVisibility?(item.id)
                            } label: {
                                Image(systemName: item.hidden ? "eye.slash" : "eye")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(item.hidden ? ui.faint : ui.dim)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                            .help(item.hidden ? "Show in 3D Stage" : "Hide in 3D Stage")

                            Button {
                                let flags = NSEvent.modifierFlags
                                let additive = flags.contains(.shift) || flags.contains(.command)
                                model.onSelectModel?(item.id, additive)
                                model.onFocusViewport?()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        let iconTint: Color = {
                                            if item.selected { return ui.accent }
                                            switch item.itemKind {
                                            case .model: return ui.catLiveIO
                                            case .camera: return Color(red: 0.34, green: 0.84, blue: 0.98)
                                            case .light: return Color(red: 1.0, green: 0.78, blue: 0.30)
                                            }
                                        }()
                                        let symbolName = (item.selected && item.iconName != "sparkles") ? "\(item.iconName).fill" : item.iconName
                                        Image(systemName: symbolName)
                                            .font(.system(size: 10))
                                            .foregroundStyle(iconTint)
                                        Text(item.name)
                                            .font(.system(size: 11, weight: item.selected ? .semibold : .regular))
                                            .foregroundStyle(item.hidden ? ui.faint : (item.selected ? ui.text : ui.dim))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.formatLabel)
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(ui.faint)
                                    }
                                    Text(item.subtitle.isEmpty ? "\(item.vertexCount) verts · \(item.triangleCount) tris" : item.subtitle)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(ui.faint)
                                    if !item.layerNames.isEmpty {
                                        Text("Layers: \(item.layerNames.prefix(3).joined(separator: ", "))")
                                            .font(.system(size: 8.5, design: .monospaced))
                                            .foregroundStyle(ui.dim)
                                            .lineLimit(1)
                                    }
                                    if !item.wiredChannels.isEmpty {
                                        Text("Wired: \(item.wiredChannels.joined(separator: ", "))")
                                            .font(.system(size: 8.5, design: .monospaced))
                                            .foregroundStyle(ui.accent)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 7).padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background((item.selected ? ui.raised : ui.chassis.opacity(0.65)), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(item.primary ? ui.accent : (item.selected ? ui.accent.opacity(0.55) : ui.line), lineWidth: item.primary ? 1.5 : 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(String(format: "Orbit %.0f° / %.0f°", model.yaw, model.pitch))
                    Spacer()
                    Text(String(format: "d %.1f", model.distance))
                }
                Text("W Move · E Rotate · T Scale · ⌫ Delete · R-drag Orbit · M/⇧R Pan")
                    .font(.system(size: 8.5))
                    .foregroundStyle(ui.faint)
                    .lineLimit(2)
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(ui.faint)
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .background(ui.panel.opacity(0.90), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ui.line, lineWidth: 1))
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }
}

private struct Stage3DQuadOverlay: View {
    @Bindable var model: Stage3DModel
    private var ui: UIColors { model.ui }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: geo.size.width * 0.5, y: 0))
                    p.addLine(to: CGPoint(x: geo.size.width * 0.5, y: geo.size.height))
                    p.move(to: CGPoint(x: 0, y: geo.size.height * 0.5))
                    p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height * 0.5))
                }
                .stroke(ui.line.opacity(0.85), lineWidth: 1)

                quadTag("PERSP").position(x: 34, y: 14)
                quadTag("TOP").position(x: geo.size.width * 0.5 + 26, y: 14)
                quadTag("FRONT").position(x: 34, y: geo.size.height * 0.5 + 14)
                quadTag("RIGHT").position(x: geo.size.width * 0.5 + 32, y: geo.size.height * 0.5 + 14)
            }
        }
        .allowsHitTesting(false)
    }

    private func quadTag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(ui.dim)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(ui.panel.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
    }
}

private struct Stage3DCommandBar: View {
    @Bindable var model: Stage3DModel
    private var ui: UIColors { model.ui }

    var body: some View {
        HStack(spacing: 6) {
            Text("3D ›")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ui.accent)
            TextField("Command (add shape3d | move x y z | rotate x y z | scale s | 4view | frame | pass normals | capture_passes)", text: $model.commandText)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(ui.text)
                .onSubmit {
                    let cmd = model.commandText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cmd.isEmpty else { return }
                    model.commandStatus = model.onRunCommand?(cmd) ?? ""
                    model.commandText = ""
                }
            if !model.commandStatus.isEmpty {
                Text(model.commandStatus)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(ui.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 260, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ui.panel.opacity(0.95))
        .overlay(alignment: .top) { Rectangle().fill(ui.line).frame(height: 1) }
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }
}

private struct Stage3DEmptyView: View {
    @Bindable var model: Stage3DModel
    private var ui: UIColors { model.ui }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(ui.catLiveIO)
            Text("3D Stage")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ui.text)
            Text("Drop 3D models or add procedural shapes, clones, arrays, splats, and venues.")
                .font(.system(size: 11))
                .foregroundStyle(ui.dim)
                .multilineTextAlignment(.center)
            Text("USD · OBJ · glTF · GLB · PLY · STL · 3DM · STEP · IGES · SPLAT")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(ui.faint)
            HStack(spacing: 8) {
                Button {
                    model.onAddSpatialNode?("shape3d")
                } label: {
                    Label("Add Shape 3D", systemImage: "cube")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(ui.control, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.accent, lineWidth: 1))
                }
                .buttonStyle(.plain)
                Button {
                    model.onOpenModelFile?()
                } label: {
                    Label("Open 3D File…", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ui.text)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(ui.control, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ui.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ui.panel.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ui.line, lineWidth: 1))
        .environment(\.ui, ui)
        .environment(\.colorScheme, ui.dark ? .dark : .light)
    }
}
