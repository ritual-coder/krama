// Krama app shell, Phase 1: one window of tiled terminal panes on the Metal canvas.
//
//   krama                                     normal use: your login shell
//   krama --debug-idle <seconds> <out.png> for automated checks driven from outside (the
//                                             krm CLI): no keyboard focus, no scripted
//                                             input; saves the canvas as a PNG, quits.
//   krama --debug-run <seconds> <out.png>  for automated checks: no keyboard focus; types,
//                                             splits, resizes and selects through the same
//                                             code paths as real input, saves the canvas as a
//                                             PNG, prints the selection, quits. It never
//                                             touches the clipboard.
import AppKit
import CoreMedia
import KramaCommands
import KramaCore
import KramaRender
import KramaTerminal
import KramaWeb
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CanvasView: NSView {
    let context: RenderContext
    let compositor: Compositor
    let metalLayer = CAMetalLayer()
    var displayLink: CAMetalDisplayLink?
    var needsPresent = true
    var lastRenderedNodeIDs: Set<NodeID> = []
    var stage3DLiveCamera = Stage3DCamera()
    var stage3DLiveCameraRevision: UInt64 = 0
    var stage3DLiveCameraLastStep: CFTimeInterval = CACurrentMediaTime()
    var atlas: GlyphAtlas?

    /// The graph is the truth about what exists; `panes` holds the live object per record.
    var graph = Graph()
    var panes: [NodeID: CanvasNode] = [:]
    func terminal(_ id: NodeID) -> TerminalNode? { panes[id] as? TerminalNode }
    var patchbayState = PatchbayState()
    let signalEngine = SignalNodeEngine()
    var signalHistory = SignalHistory()
    var lastSignalTick: CFTimeInterval?
    let liveThumbs = LiveThumbPool()
    var onPatchbayChanged: (() -> Void)?
    var patchbayViewportAnchor: (() -> Point2D?)?
    var pendingPatchbayDropPoint: Point2D?
    var onPatchbayNodeCreated: ((NodeID) -> Void)?
    var paneLayout: PaneLayout? {
        didSet {
            if draggingDivider == nil, oldValue != nil, paneLayout != oldValue {
                emit("layout_changed", ["panes": .array((paneLayout?.panes ?? []).map { nameJSON($0) })])
            }
        }
    }
    var focused: NodeID? {
        didSet {
            if let f = focused, terminal(f) != nil { lastTerminal = f }
            if focused != oldValue { onSelectionChange?(); emit("selection_changed", ["name": nameJSON(focused)]) }
            // The keyboard follows the selection into and out of code editors.
            if let editor = focused.flatMap({ editors[$0] }) {
                if window?.firstResponder !== editor.textView { window?.makeFirstResponder(editor.textView) }
            } else if window?.firstResponder is CodeTextView {
                window?.makeFirstResponder(self)
            }
        }
    }
    /// Told when a different pane is selected (the inspector follows the selection).
    var onSelectionChange: (() -> Void)?

    // MARK: Events (`krm events`, KRAMA_SPEC.md Phase 4 item 8)

    /// What `krm events` can report.
    static let eventKinds = ["pane_opened", "pane_closed", "pane_minimized", "pane_restored", "pane_moved", "pane_renamed",
                             "layout_changed", "selection_changed", "setting_changed", "shader_error", "shader_fixed",
                             "snapshot_saved", "snapshot_restored", "vault_indexed", "recording_error", "audio_error",
                             "cue_fired", "cue_captured", "timeline_trigger", "timeline_record", "clock_changed", "show_mode", "transport_changed", "clip_ended", "web_signal", "web_data"]
    /// Handed each event (the socket server sends it to listeners).
    var onEvent: ((String, [String: JSONValue]) -> Void)?
    func emit(_ kind: String, _ fields: [String: JSONValue]) { onEvent?(kind, fields) }
    func nameJSON(_ id: NodeID?) -> JSONValue { id.flatMap { graph.snapshot.nodes[$0]?.name }.map { .string($0) } ?? .null }
    /// Each shader's error revision last reported, so a change is sent once.
    var reportedErrors: [NodeID: Int] = [:]
    /// Keys go here while a preview has the focus, so clicking a picture never swallows typing.
    var lastTerminal: NodeID?
    var paneCounter = 0

    var dragAnchor: (pane: NodeID, cell: (x: Int, y: Int))?
    var shaderDrag: (id: NodeID, start: SIMD2<Float>)?
    var surfaceDrag: (id: NodeID, handle: SurfaceNode.DragHandle)?
    var modelDrag: (id: NodeID, lastPixel: CGPoint, pan: Bool)?
    var scrollRemainder: CGFloat = 0
    private(set) var config: KramaConfig
    /// The deep canvas chassis & gutters behind every tile (Option 1A).
    var clear: MTLClearColor
    struct ChromeTextures {
        var separator: MTLTexture
        var focus: MTLTexture
        var surfaceFill: MTLTexture
        var headerNormal: MTLTexture
        var headerFocused: MTLTexture
        var tileBorder: MTLTexture
        var cornerPill: MTLTexture?
        var category: [String: (solid: MTLTexture, soft: MTLTexture)]
    }
    var chrome: ChromeTextures?

    func categoryBucket(for kind: String) -> String {
        switch kind {
        case "shader", "mix", "group", "feedback", "transform", "level", "blur", "switch", "displace", "edge", "key", "lut": return "shader"
        case "video", "clip", "vision", "surface": return "video"
        case "image": return "image"
        case "audio", "audio-bands", "lfo", "envelope", "sequencer", "math", "map", "counter", "compare", "gate", "sample-hold", "delay", "smooth", "trigger", "clock", "spread", "pd": return "audio"
        case "app", "web", "model", "particles3d", "pointmat", "camera-in", "syphon-in", "syphon-out", "ndi-in", "ndi-out", "osc-out", "midi-out", "dmx", "output", "cue": return "app"
        case "terminal": return "terminal"
        case "code": return "code"
        default: return "document"
        }
    }

    func shortKindBadge(for kind: String) -> String {
        switch kind {
        case "shader": return "ISF"
        case "mix": return "MIX"
        case "feedback": return "FDBK"
        case "transform": return "XFRM"
        case "level": return "LVL"
        case "blur": return "BLUR"
        case "switch": return "SWCH"
        case "displace": return "DISP"
        case "edge": return "EDGE"
        case "key": return "KEY"
        case "lut": return "LUT"
        case "surface": return "MAP"
        case "clip": return "CLIP"
        case "cue": return "CUE"
        case "video": return "VID"
        case "image": return "IMG"
        case "audio": return "AUD"
        case "audio-bands": return "BEAT"
        case "app": return "APP"
        case "web": return "WEB"
        case "model": return "3D"
        case "particles3d": return "PTCL"
        case "pointmat": return "PTMAT"
        case "camera-in": return "CAM"
        case "monitor": return "MON"
        case "mlx": return "MLX"
        case "vision-pose": return "POSE"
        case "agent": return "AI"
        case "syphon-in", "syphon-out": return "SYPHON"
        case "ndi-in", "ndi-out": return "NDI"
        case "osc-out": return "OSC"
        case "midi-out": return "MIDI"
        case "dmx": return "DMX"
        case "output": return "OUT"
        case "terminal": return "TERM"
        case "code": return "CODE"
        case "text": return "TXT"
        case "markdown": return "MD"
        case "pdf": return "PDF"
        case "document": return "DOC"
        default: return kind.uppercased()
        }
    }

    var activePalette: Theme.Palette {
        let dark = config.theme == .system
            ? (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            : config.terminal.background.isDark
        return config.theme.palette(terminal: config.terminal, darkMode: dark)
    }

    func updateClearColor() {
        let ch = activePalette.chassis
        clear = MTLClearColor(red: ch.r, green: ch.g, blue: ch.b, alpha: 1)
    }

    func makeChromeTextures() {
        let pal = activePalette
        let scale = window?.backingScaleFactor ?? 2
        guard let separator = try? makeColorTexture((pal.line.r, pal.line.g, pal.line.b), context: context),
              let focus = try? makeColorTexture((pal.accent.r, pal.accent.g, pal.accent.b), context: context),
              let surfaceFill = try? makeColorTexture((pal.surface.r, pal.surface.g, pal.surface.b), context: context),
              let headerNormal = try? makeColorTexture((pal.panel.r, pal.panel.g, pal.panel.b), context: context),
              let headerFocused = try? makeColorTexture((pal.raised.r, pal.raised.g, pal.raised.b), context: context),
              let tileBorder = try? makeColorTexture((pal.line.r, pal.line.g, pal.line.b), alpha: 0.9, context: context) else { return }

        var categories: [String: (solid: MTLTexture, soft: MTLTexture)] = [:]
        for bucket in ["shader", "video", "image", "audio", "app", "terminal", "code", "document"] {
            let c = pal.categoryColor(for: bucket)
            if let solid = try? makeColorTexture((c.r, c.g, c.b), alpha: 1, context: context),
               let soft = try? makeColorTexture((c.r, c.g, c.b), alpha: 0.48, context: context) {
                categories[bucket] = (solid, soft)
            }
        }
        let pill = try? makePillBoxTexture(
            width: 58 * scale,
            height: 20 * scale,
            cornerRadius: 4,
            fill: (pal.chassis.r, pal.chassis.g, pal.chassis.b, 0.86),
            border: (pal.line.r, pal.line.g, pal.line.b, 0.92),
            context: context,
            scale: scale
        )
        chrome = ChromeTextures(
            separator: separator,
            focus: focus,
            surfaceFill: surfaceFill,
            headerNormal: headerNormal,
            headerFocused: headerFocused,
            tileBorder: tileBorder,
            cornerPill: pill,
            category: categories
        )
    }

    let socketPath: String

    init(frame: NSRect, context: RenderContext, config: KramaConfig, socketPath: String) throws {
        self.context = context
        self.config = config
        self.socketPath = socketPath
        ShaderPreprocessor.setConfiguredSearchPaths(config.codeIncludePaths)
        let ch = config.theme.palette(terminal: config.terminal, darkMode: config.terminal.background.isDark).chassis
        clear = MTLClearColor(red: ch.r, green: ch.g, blue: ch.b, alpha: 1)
        compositor = try Compositor(context: context)
        super.init(frame: frame)
        metalLayer.device = context.device
        metalLayer.pixelFormat = RenderContext.pixelFormat
        // While the window is being resized, macOS shows the last frame until a new one is
        // drawn. Its default is to stretch that frame to the new size, which squashes the
        // text. Pinned to the top-left instead, the text keeps its size; the uncovered edge
        // shows the background colour (set in fitToView) for that moment.
        layerContentsPlacement = .topLeft
        layerContentsRedrawPolicy = .duringViewResize
        wantsLayer = true
        registerForDraggedTypes(WebPaneView.acceptedFileDragTypes)
        history.limit = config.historyLimit
        gamepad.deadzone = config.gamepadDeadzone
        bpm = config.defaultBPM
        showDeck = ShowDeckState(layers: config.deckLayers, columns: config.deckColumns)
        showDeck.defaultQuantize = LaunchQuantization(rawValue: config.deckDefaultQuantize) ?? .free
        showDeck.blindPreview = config.deckBlindPreview
        controlSurface.scope = ControlSurfaceState.Scope(rawValue: config.controlSurfaceDefaultScope) ?? .auto
        if config.controlSurfaceRememberWorkspace {
            restoreWorkspaceControlSurface()
        }
        _ = NDIRuntime.shared.reload(customPath: config.ndiRuntimePath)
        let extClock = externalClock
        midi?.onSystemMessage = { status, d1, d2, hostTime in
            extClock.handleMIDISystem(status: status, data1: d1, data2: d2, hostTime: hostTime)
        }
        midi?.onSysEx = { bytes, hostTime in
            extClock.handleMIDISysEx(bytes, hostTime: hostTime)
        }
        startOSC()
        startOSCQuery()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var acceptsFirstResponder: Bool { true }

    var focusedSession: TerminalSession? {
        (focused.flatMap(terminal) ?? lastTerminal.flatMap { minimized.contains($0) ? nil : terminal($0) }  // not a minimized one
            ?? paneLayout?.panes.lazy.compactMap(terminal).first)?.session
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, atlas == nil else { return }
        do {
            // Set again in viewDidChangeBackingProperties when the window moves to a screen
            // with another pixel density.
            let scale = window.backingScaleFactor
            metalLayer.contentsScale = scale
            atlas = try GlyphAtlas(device: context.device, fontName: config.terminal.fontFamily,
                                   pointSize: config.terminal.fontSize, scale: scale)
            updateClearColor()
            makeChromeTextures()
            try addPane(sideBySide: true)

            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.delegate = self
            // Frames are asked for one display refresh ahead, not two (the default): a frame
            // takes well under a millisecond, and a knob shows on screen a frame sooner.
            link.preferredFrameLatency = 1
            link.add(to: .main, forMode: .common)
            displayLink = link
            applyTargetFPS()
            backgroundActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated],
                reason: "Krama live patches and Syphon/NDI output"
            )
            let pTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.runPatchesWithoutFrames(); self?.reportShaderErrors() }
            }
            RunLoop.main.add(pTimer, forMode: .common)
            patchTimer = pTimer
        } catch {
            FileHandle.standardError.write(Data("Krama: \(error)\n".utf8))
            NSApp.terminate(nil)
        }
    }

    func applyTargetFPS() {
        let fps = Float(min(max(config.targetFPS, 15), 240))
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, fps), maximum: fps, preferred: fps)
    }

    // MARK: Panes

    /// Start a login shell in a new pane, splitting the focused one (or filling the window).
    func addPane(sideBySide: Bool) throws {
        _ = try openTerminalPane(sideBySide: sideBySide)
    }

    @discardableResult
    func openTerminalPane(requestedName: String? = nil, directory: String? = nil, scrollback: String? = nil, sideBySide: Bool = true) throws -> String {
        if showModeState.isActive && !panes.isEmpty {
            throw CommandError("cannot open new panes while Show Mode is active")
        }
        guard let atlas else { throw CommandError("terminal glyph atlas not ready") }
        let env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"] ?? "/bin/zsh"
        var childEnv = env
        childEnv["TERM"] = "xterm-256color"
        childEnv["COLORTERM"] = "truecolor"
        childEnv["TERM_PROGRAM"] = "Krama"
        // So `krm` works inside the pane: where the app listens, which pane this is, and
        // the folder holding the CLI (it is built next to the app).
        paneCounter += 1
        let candidate = (requestedName?.isEmpty == false) ? requestedName! : "terminal\(paneCounter)"
        let name = graph.snapshot.uniqueName(candidate)
        childEnv["KRAMA_SOCKET"] = socketPath
        childEnv["KRAMA_PANE"] = name
        if let tools = Bundle.main.executableURL?.deletingLastPathComponent().path {
            childEnv["PATH"] = tools + ":" + (childEnv["PATH"] ?? "/usr/bin:/bin")
        }
        let targetDir: String = {
            if let directory, !directory.isEmpty {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue {
                    return directory
                }
            }
            return NSHomeDirectory()
        }()
        let session = try TerminalSession(
            cols: 80, rows: 24, command: [shell],
            argv0: "-" + (shell as NSString).lastPathComponent,  // leading dash = login shell
            environment: childEnv, directory: targetDir)
        if let scrollback, !scrollback.isEmpty {
            session.restoreScrollback(scrollback)
        }

        let record = NodeRecord(name: name, kind: "terminal", outputs: [Port("out", .texture)])
        let id = try graph.add(record)
        let node: TerminalNode
        do {
            node = try TerminalNode(id: id, session: session, context: context, atlas: atlas)
        } catch {
            try? graph.remove(id)
            throw error
        }
        applyColors(to: node)
        // Deferred: the session reports its exit from inside its own read handler.
        session.onExit = { [weak self] in DispatchQueue.main.async { self?.closePane(id) } }
        session.startReading()

        if config.paneStyle == .header {
            labels[id] = makeTag(record.name, kind: record.kind)
        }
        place(node, sideBySide: sideBySide)
        assignPatchbayPositionOnCreate(for: id)
        return name
    }

    /// Documents use the theme's colours and the terminal font for plain text.
    var documentStyle: DocumentNode.Style {
        DocumentNode.Style(foreground: config.terminal.foreground, background: config.terminal.background,
                           monoFont: config.terminal.fontFamily, fontSize: config.terminal.fontSize)
    }

    func applyColors(to node: TerminalNode) {
        func rgba(_ c: KramaCore.RGBColor) -> SIMD4<Float> { SIMD4(Float(c.r), Float(c.g), Float(c.b), 1) }
        node.foreground = rgba(config.terminal.foreground)
        node.background = rgba(config.terminal.background)
        node.selectionBackground = rgba(config.terminal.selection)
    }

    /// The glow behind canvas text: the theme's background, so it reads on any picture.
    var labelShadow: (r: CGFloat, g: CGFloat, b: CGFloat) {
        let ch = activePalette.chassis
        return (ch.r, ch.g, ch.b)
    }

    func makeTag(_ name: String, kind: String = "document", centered: Bool = false) -> (normal: MTLTexture, selected: MTLTexture)? {
        let scale = window?.backingScaleFactor ?? 2
        let pal = activePalette
        let fg: (r: CGFloat, g: CGFloat, b: CGFloat) = (CGFloat(pal.text.r), CGFloat(pal.text.g), CGFloat(pal.text.b))
        if centered {
            let accentTuple: (r: CGFloat, g: CGFloat, b: CGFloat) = (CGFloat(pal.accent.r), CGFloat(pal.accent.g), CGFloat(pal.accent.b))
            guard let normal = try? makeLabelTexture(name, context: context, scale: scale, background: nil, textColor: fg, shadow: labelShadow, centered: true),
                  let selected = try? makeLabelTexture(name, context: context, scale: scale, background: nil, textColor: fg,
                                                       underline: accentTuple, shadow: labelShadow, centered: true) else { return nil }
            return (normal, selected)
        }
        let cat = pal.patchbayCategoryColor(forKind: kind)
        let dot: (r: CGFloat, g: CGFloat, b: CGFloat) = (CGFloat(cat.r), CGFloat(cat.g), CGFloat(cat.b))
        let sel: (r: CGFloat, g: CGFloat, b: CGFloat) = config.nodeColorMode == .full
            ? dot
            : (CGFloat(pal.accent.r), CGFloat(pal.accent.g), CGFloat(pal.accent.b))
        let badge = shortKindBadge(for: kind)

        if config.paneStyle == .header {
            guard let normal = try? makePaneBadgeTexture(
                    name, kindBadge: badge, dotColor: dot, background: nil, borderColor: nil,
                    textColor: fg, badgeColor: dot, context: context, scale: scale),
                  let selected = try? makePaneBadgeTexture(
                    name, kindBadge: badge, dotColor: dot,
                    background: (sel.r, sel.g, sel.b, 0.18),
                    borderColor: (sel.r, sel.g, sel.b, 0.85),
                    textColor: fg, badgeColor: sel, cornerRadius: 3, context: context, scale: scale) else { return nil }
            return (normal, selected)
        } else {
            let borderNorm: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = config.nodeColorMode == .full
                ? (dot.r, dot.g, dot.b, 0.65)
                : (CGFloat(pal.line.r), CGFloat(pal.line.g), CGFloat(pal.line.b), 0.90)
            let chassisBg: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (CGFloat(pal.chassis.r), CGFloat(pal.chassis.g), CGFloat(pal.chassis.b), 0.86)
            let raisedBg: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (CGFloat(pal.raised.r), CGFloat(pal.raised.g), CGFloat(pal.raised.b), 0.94)
            guard let normal = try? makePaneBadgeTexture(
                    name, kindBadge: badge, dotColor: dot,
                    background: chassisBg,
                    borderColor: borderNorm,
                    textColor: fg, badgeColor: dot, cornerRadius: 4, context: context, scale: scale),
                  let selected = try? makePaneBadgeTexture(
                    name, kindBadge: badge, dotColor: dot,
                    background: raisedBg,
                    borderColor: (sel.r, sel.g, sel.b, 0.95),
                    textColor: fg, badgeColor: sel, cornerRadius: 4, context: context, scale: scale) else { return nil }
            return (normal, selected)
        }
    }

    func syncAllLabels() {
        for id in allPanes {
            guard let rec = graph.snapshot.nodes[id] else { continue }
            if config.paneStyle == .header || terminal(id) == nil || minimized.contains(id) {
                labels[id] = makeTag(rec.name, kind: rec.kind)
            } else {
                labels[id] = nil
            }
        }
    }

    /// Draw the glyphs again for the current font and the window's current pixel density.
    func rebuildGlyphs() {
        guard let window,
              let atlas = try? GlyphAtlas(device: context.device, fontName: config.terminal.fontFamily,
                                          pointSize: config.terminal.fontSize, scale: window.backingScaleFactor) else { return }
        self.atlas = atlas
        for node in panes.values.compactMap({ $0 as? TerminalNode }) { try? node.setAtlas(atlas) }
    }

    /// The window moved to a screen with another pixel density (a Retina laptop screen and
    /// an ordinary external monitor differ by 2x). Everything drawn in pixels is redone for
    /// it: the layer's scale, the glyphs, the name tags, and the canvas size.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window, atlas != nil, metalLayer.contentsScale != window.backingScaleFactor else { return }
        metalLayer.contentsScale = window.backingScaleFactor
        rebuildGlyphs()
        makeChromeTextures()
        syncAllLabels()
        cornerTextures = [:]; cornerAccentTextures = [:]; errorLabels = [:]; statusLabels = [:]  // redrawn in the new colours
        fitToView()
    }

    /// Debug: whether the layer, its drawable and the window agree on pixel density.
    func debugScaleReport() -> String {
        let scale = window?.backingScaleFactor ?? 0, expected = convertToBacking(bounds).size
        let ok = metalLayer.contentsScale == scale && metalLayer.drawableSize == expected
        return "window scale \(scale), layer scale \(metalLayer.contentsScale), drawable \(metalLayer.drawableSize), view in pixels \(expected): \(ok ? "consistent" : "MISMATCH")"
    }

    /// New settings, applied at once: font, colours, the selected-tag colour, drop action.
    func apply(_ new: KramaConfig) {
        let fontChanged = new.terminal.fontFamily != config.terminal.fontFamily || new.terminal.fontSize != config.terminal.fontSize
        let bpmChanged = new.defaultBPM != config.defaultBPM
        let ndiChanged = new.ndiRuntimePath != config.ndiRuntimePath
        let prefixChanged = new.syphonServerPrefix != config.syphonServerPrefix
        let quantChanged = new.deckDefaultQuantize != config.deckDefaultQuantize
        let blindChanged = new.deckBlindPreview != config.deckBlindPreview
        let scopeChanged = new.controlSurfaceDefaultScope != config.controlSurfaceDefaultScope
        let includePathsChanged = new.codeIncludePaths != config.codeIncludePaths
        let oldLayers = config.deckLayers
        let oldColumns = config.deckColumns
        config = new
        if includePathsChanged {
            ShaderPreprocessor.setConfiguredSearchPaths(new.codeIncludePaths)
            for case let shader as ShaderNode in panes.values {
                shader.reloadFile()
            }
        }
        updateClearColor()
        let terminals = panes.values.compactMap { $0 as? TerminalNode }
        if fontChanged { rebuildGlyphs() }
        terminals.forEach(applyColors)
        for document in panes.values.compactMap({ $0 as? DocumentNode }) { document.setStyle(documentStyle) }
        let pal = activePalette
        for web in panes.values.compactMap({ $0 as? WebNode }) { web.applyTheme(pal) }
        for editor in editors.values {
            editor.setOverShader(new.codeOverShader)
            editor.overShaderDim = new.codeOverShaderDim
            editor.autoSave = new.codeAutoSave
            editor.compileDelay = new.codeCompileDelay
        }
        for case let mix as MixNode in panes.values {
            mix.crossfaderCurve = new.mixCrossfaderCurve
        }
        deckProgramMix?.crossfaderCurve = new.mixCrossfaderCurve
        for case let surf as SurfaceNode in panes.values {
            surf.meshSubdivisions = new.surfaceMeshSubdivisions
            surf.snapHandles = new.surfaceSnapHandles
        }
        for case let model as Model3DNode in panes.values {
            model.applyStageSettings(
                renderPass: new.stageRenderPass,
                showGrid: new.stageShowGrid,
                showAxes: new.stageShowAxes,
                background: new.stageBackground
            )
        }
        if quantChanged { showDeck.defaultQuantize = LaunchQuantization(rawValue: new.deckDefaultQuantize) ?? .free }
        if blindChanged { showDeck.blindPreview = new.deckBlindPreview }
        if new.deckLayers != oldLayers {
            while showDeck.layers.count < new.deckLayers { showDeck.addLayer() }
        }
        if new.deckColumns != oldColumns {
            while showDeck.columns < new.deckColumns { showDeck.addColumn() }
        }
        if scopeChanged {
            controlSurface.scope = ControlSurfaceState.Scope(rawValue: new.controlSurfaceDefaultScope) ?? .auto
        }
        history.limit = new.historyLimit
        gamepad.deadzone = new.gamepadDeadzone
        if bpmChanged { bpm = new.defaultBPM }
        if new.audioSmoothing == 0 { smoothedAudio.removeAll() }
        if ndiChanged { _ = NDIRuntime.shared.reload(customPath: new.ndiRuntimePath) }
        if prefixChanged {
            for (id, pub) in syphonPublishers {
                let name = graph.snapshot.nodes[id]?.name ?? id.raw.uuidString
                pub.updateName("\(new.syphonServerPrefix) - \(name)")
            }
        }
        applyTargetFPS()
        makeChromeTextures()
        startOSC()
        startOSCQuery()
        syncAllLabels()
        cornerTextures = [:]; cornerAccentTextures = [:]; errorLabels = [:]; statusLabels = [:]  // redrawn in the new colours
        fitToView()
    }

    /// Give a node a pane by splitting another pane (or filling the window).
    /// - Parameters:
    ///   - target: the pane to split; the focused pane when nil.
    ///   - focus: false keeps the keyboard where it was, for nodes that take no typing.
    func place(_ node: CanvasNode, splitting target: NodeID? = nil, sideBySide: Bool, focus: Bool = true) {
        panes[node.id] = node
        startValues[node.id] = Dictionary(uniqueKeysWithValues: node.paramSpecs.compactMap { s in node.paramValue(s.name).map { (s.name, $0) } })
        paneLayout = paneLayout.flatMap { l in (target ?? focused).map { l.splitting($0, with: node.id, sideBySide: sideBySide) } } ?? .pane(node.id)
        emit("pane_opened", ["name": nameJSON(node.id), "kind": graph.snapshot.nodes[node.id].map { .string($0.kind) } ?? .null])
        if focus || focused == nil { focused = node.id }
        fitToView()
    }

    /// The most recent preview still on the canvas. The next preview goes under it, so
    /// previews stack in a column and the terminal keeps its width.
    var lastPreview: NodeID?
    // Stored state for CanvasView+Patches.swift
    var patches = PatchTable()
    let midi = try? MIDIInput()
    let gamepad = GamepadInput()
    var macros: [String: Double] = [:]
    var masterClock = MasterClock()
    let externalClock = ExternalClockEngine()
    var lastExternalClockLocked = false
    var lastMIDIClockOutTick: Int64 = -1
    var lastMIDIClockOutPlaying = false
    var midiClockOutput: MIDIOutput?
    var osc: OSCLink?
    var oscProblem: String?
    var oscSent: [String: Float] = [:]
    // Phase 10: OSCQuery server, MQTT broker client, Serial/Firmata bus source, and MCP Host bus bridge
    var oscQueryServer: OSCQueryServer?
    var oscQueryProblem: String?
    let mqtt = MQTTBusClient()
    let serialIO = SerialBusSource()
    var activeDraftStreamTask: Task<Int, Error>?
    var activeDraftStreamPort: String?
    var isSavePanelOpen = false
    var mcpBusValuesProvider: ((String) -> Double?)?
    var selectedMoodboardIDsProvider: (() -> Set<String>)?
    var onMoodboardMutated: (() -> Void)?
    var onExecuteAIStudioActions: (([LocalAIStudioAction], _ preferredShaderPath: String?) async -> AgentNode.ActionExecutionReport)?
    var commandCatalogProvider: (() -> String)?
    var onAIStateChanged: (() -> Void)?
    var patched: [NodeID: [String: ParamValue]] = [:]
    var lastPatchTick: CFTimeInterval?
    var smoothedAudio: [String: Double] = [:]
    var patchTimer: Timer?
    var backgroundActivity: NSObjectProtocol?
    var offscreenRenderedSinceDraw = false
    var lastFrameTick: CFTimeInterval?
    var learner: Learner?
    var learnTimer: Timer?
    var history = History()
    var snapshotPictures: [Int: NSImage] = [:]

    /// Each node's settings as it opened: what Reset in the inspector goes back to.
    var startValues: [NodeID: [String: ParamValue]] = [:]
    /// Name tags shown on preview panes: the node's name, which is what `krm rm` takes.
    /// Each is drawn twice, plain and selected, so selecting one swaps a texture.
    var labels: [NodeID: (normal: MTLTexture, selected: MTLTexture)] = [:]
    /// A shader's current compile error drawn as a label, with the error revision it shows.
    var errorLabels: [NodeID: (revision: Int, texture: MTLTexture?)] = [:]
    /// Live status badge texture cached per pane (minimized window, missing NDI runtime, waiting Syphon).
    var statusLabels: [NodeID: (text: String, texture: MTLTexture?)] = [:]
    /// Active per-node Syphon servers when a pane's `publish_syphon` toggle is on.
    var syphonPublishers: [NodeID: SyphonPublisher] = [:]
    /// The tag whose name Cmd+C copies, after a click on it.
    var selectedTag: NodeID?

    /// A tag's rectangle in canvas pixels: the pane's top-left corner, shrunk to fit if the
    /// name is wider than the pane (shortcut: shrinks the text instead of eliding it).
    /// The buttons in every pane's top-right corner, right to left: ✕ closes the pane (a
    /// terminal's shell ends), □ shows only this pane (again: the others come back), – minimizes it.
    enum CornerButton: CaseIterable { case close, solo, minimize }
    var cornerTextures: [CornerButton: MTLTexture] = [:]
    var cornerAccentTextures: [CornerButton: MTLTexture] = [:]
    var hoverPixel: CGPoint?
    var cornerTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cornerTracking { removeTrackingArea(cornerTracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        cornerTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(canvasPixel(convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(nil)
    }

    func updateHover(_ pixel: CGPoint?) {
        let oldButton = hoverPixel.flatMap { button(at: $0) }
        let newButton = pixel.flatMap { button(at: $0) }
        let oldStrip = terminalTopStripPane(at: hoverPixel)
        let newStrip = terminalTopStripPane(at: pixel)
        hoverPixel = pixel
        if oldButton?.id != newButton?.id || oldButton?.button != newButton?.button || oldStrip != newStrip {
            needsPresent = true
        }
    }

    func terminalTopStripPane(at pixel: CGPoint?) -> NodeID? {
        guard let pixel else { return nil }
        let topStrip = 36 * (window?.backingScaleFactor ?? 2)
        return tileFrames().first { id, frame in
            terminal(id) != nil && frame.contains(pixel) && pixel.y <= frame.minY + topStrip
        }?.key
    }

    func cornerRects(in frame: CGRect) -> [(button: CornerButton, rect: CGRect)] {
        let scale = window?.backingScaleFactor ?? 2
        if cornerTextures.isEmpty {
            let accent = activePalette.accent
            let accentColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (accent.r, accent.g, accent.b)
            for (button, symbol) in [(CornerButton.close, "✕"), (.solo, "□"), (.minimize, "–")] {
                cornerTextures[button] = makeTag(symbol, centered: true)?.normal  // level with each other
                cornerAccentTextures[button] = try? makeLabelTexture(symbol, context: context, scale: scale, background: nil,
                                                                      textColor: accentColor, shadow: labelShadow, centered: true)
            }
        }
        let margin: CGFloat = 5 * scale
        var right = frame.maxX - margin, result: [(button: CornerButton, rect: CGRect)] = []
        for button in CornerButton.allCases {
            guard let texture = cornerTextures[button] else { continue }
            let w = CGFloat(texture.width), h = CGFloat(texture.height)
            let y: CGFloat
            if config.paneStyle == .header {
                y = frame.minY + (headerBarHeight - h) / 2
            } else {
                y = frame.minY + 4 * scale
            }
            let placed = CGRect(x: right - w, y: y, width: w, height: h)
            result.append((button, placed))
            right = placed.minX
        }
        return result
    }

    // MARK: Minimize and solo (the – and □ buttons, `krm minimize`, `krm focus`)

    /// Previews taken out of the layout: still playing and wired, shown as name chips along
    /// the bottom of the canvas; clicking a chip puts the pane back.
    var minimized: [NodeID] = []
    /// The preview □ was pressed on and the previews it minimized, which pressing it again brings back.
    var soloed: (id: NodeID, others: [NodeID])?
    /// Every pane, laid out or minimized.
    var allPanes: [NodeID] { (paneLayout?.panes ?? []) + minimized }
    func isMinimized(_ id: NodeID) -> Bool { minimized.contains(id) }

    func finishRestoreMinimized(_ id: NodeID) {
        let name = graph.snapshot.nodes[id]?.name ?? "pane"
        if terminal(id) != nil, config.paneStyle != .header { labels[id] = nil }
        emit("pane_restored", ["name": .string(name)])
    }

    func stashMinimized(_ id: NodeID, replacement: NodeID?) {
        let name = graph.snapshot.nodes[id]?.name ?? "pane"
        minimized.append(id)
        emit("pane_minimized", ["name": .string(name)])
        if labels[id] == nil {
            labels[id] = makeTag(name, kind: graph.snapshot.nodes[id]?.kind ?? "document")
        }
        if soloed?.id == id { soloed = nil }
        if focused == id { focused = replacement }
        if selectedTag == id { selectedTag = nil }
    }

    /// Take a pane out of the layout, or put a minimized one back (under the last preview, or
    /// beside the last pane when no preview is showing). A terminal keeps running its shell.
    func setMinimized(_ id: NodeID, _ on: Bool) throws {
        let name = graph.snapshot.nodes[id]?.name ?? "pane"
        if on {
            guard !minimized.contains(id) else { return }
            guard let layout = paneLayout else {
                throw CommandError("\(name) is not showing")
            }
            if layout.panes.count > 1, let rest = layout.removing(id) {
                paneLayout = rest
                stashMinimized(id, replacement: rest.panes.first { terminal($0) != nil } ?? rest.panes.first)
            } else if config.studioLayout {
                paneLayout = nil
                stashMinimized(id, replacement: nil)
            } else if !minimized.isEmpty {
                let replacement = minimized.removeFirst()
                finishRestoreMinimized(replacement)
                paneLayout = .pane(replacement)
                stashMinimized(id, replacement: replacement)
            } else {
                throw CommandError("\(name) is the only pane showing, so it stays")
            }
        } else {
            guard let index = minimized.firstIndex(of: id) else { return }
            minimized.remove(at: index)
            finishRestoreMinimized(id)
            if let layout = paneLayout {
                let preview = layout.panes.last { terminal($0) == nil }
                paneLayout = layout.splitting(preview ?? layout.panes.last ?? id, with: id, sideBySide: preview == nil)
            } else {
                paneLayout = .pane(id)
            }
            if focused == nil { focused = id }
        }
        fitToView()
    }

    /// □: show only this pane, minimizing other previews (or all other panes when only terminals remain);
    /// pressed again on it, bring back the panes it minimized.
    func toggleSolo(_ id: NodeID) throws {
        if let soloed, soloed.id == id {
            self.soloed = nil
            for other in soloed.others { try setMinimized(other, false) }
            return
        }
        guard let visible = paneLayout?.panes, visible.contains(id) else {
            throw CommandError("\(graph.snapshot.nodes[id]?.name ?? "it") is minimized: restore it first")
        }
        let isTerminal = terminal(id) != nil
        let preferred = visible.filter { $0 != id && (isTerminal || terminal($0) == nil) }
        let others = preferred.isEmpty ? visible.filter { $0 != id } : preferred
        guard !others.isEmpty else {
            focused = id
            needsPresent = true
            return
        }
        for other in others { try setMinimized(other, true) }
        soloed = (id, (soloed?.others ?? []).filter(minimized.contains) + others)
        focused = id
        needsPresent = true
    }

    // MARK: Dragging panes (KRAMA_SPEC.md Phase 3b step 7)

    /// A pane (or a minimized pane's chip) being dragged: grabbed by its name tag, its chip, or
    /// anywhere with ⌥; `active` once it has moved a few points.
    var paneDrag: (id: NodeID, start: CGPoint, active: Bool)?
    /// Where it would land: beside or swapped with a pane, or into the chips strip.
    var dropTarget: (target: NodeID?, side: PaneLayout.Side?, toStrip: Bool)?

    /// The landing place under a pixel: near a pane's edge, beside it on that side; in its
    /// middle, the two swap (a chip goes to its right); below the panes, the chips strip.
    func drop(at pixel: CGPoint, moving id: NodeID) -> (target: NodeID?, side: PaneLayout.Side?, toStrip: Bool)? {
        if !minimized.isEmpty, pixel.y > layoutArea.maxY, !minimized.contains(id) { return (nil, nil, true) }
        if minimized.contains(id), paneLayout == nil, pixel.y <= layoutArea.maxY { return (nil, nil, false) }
        guard let (target, f) = paneFrames().first(where: { $0.value.contains(pixel) }), target != id else { return nil }
        let x = (pixel.x - f.minX) / f.width, y = (pixel.y - f.minY) / f.height  // 0...1, y down
        if abs(x - 0.5) < 0.2, abs(y - 0.5) < 0.2 { return (target, minimized.contains(id) ? .right : .swap, false) }
        let edges: [(CGFloat, PaneLayout.Side)] = [(x, .left), (1 - x, .right), (y, .top), (1 - y, .bottom)]
        return (target, edges.min { $0.0 < $1.0 }!.1, false)
    }

    /// Put the dragged pane where `dropTarget` says.
    func finishDrop(_ id: NodeID) {
        guard let spot = dropTarget else { return }
        if spot.toStrip { try? setMinimized(id, true); return }
        if spot.target == nil, minimized.contains(id) { try? setMinimized(id, false); return }
        guard let target = spot.target, let side = spot.side else { return }
        try? place(id, beside: target, side: side)
    }

    /// Move a pane beside another or swap them; a minimized one comes back there.
    func place(_ id: NodeID, beside target: NodeID, side: PaneLayout.Side) throws {
        guard let layout = paneLayout, layout.panes.contains(target) else { throw CommandError("the pane to move it to is not showing") }
        guard id != target else { throw CommandError("a pane cannot move onto itself") }
        if let index = minimized.firstIndex(of: id) {
            minimized.remove(at: index)
            if terminal(id) != nil, config.paneStyle != .header { labels[id] = nil }
            paneLayout = layout.inserting(id, beside: target, on: side == .swap ? .right : side)
        } else {
            guard layout.panes.contains(id) else { throw CommandError("that pane is not on the canvas") }
            paneLayout = layout.moving(id, onto: target, side: side)
        }
        emit("pane_moved", ["name": nameJSON(id), "to": nameJSON(target), "side": .string(side.rawValue)])
        focused = id
        fitToView()
    }

    /// `krm agent claude`: a new terminal pane beside the selected one, running the agent with
    /// Krama's MCP server added for that session (KRAMA_SPEC.md Phase 4 item 3). The line is
    /// typed into the pane's shell, so the agent starts with the user's own PATH and setup.
    func startAgent(_ agent: String, prompt: String?, folder: String?) throws -> String {
        guard let krm = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("krm").path else {
            throw CommandError("cannot find krm next to the app")
        }
        let expanded = prompt.map { expandAgentReferences($0, selected: focused.flatMap(nodeName), describe: describeNodeForAgent) }
        let line: String
        do { line = try agentCommand(agent, krm: krm, prompt: expanded, folder: folder) } catch let e as AgentError { throw CommandError(e.message) }
        let safeLine = line.strippingControlCharacters(keepTab: true)
        try addPane(sideBySide: true)
        guard let id = focused, let session = terminal(id)?.session else { throw CommandError("could not open a terminal pane") }
        session.send(text: safeLine + "\r")  // as typed: the shell runs it once it is ready
        return "\(agent) started in \(graph.snapshot.nodes[id]?.name ?? "a new pane")"
    }

    var vaultReferenceDescriber: ((String) -> String?)?

    func describeNodeForAgent(_ name: String) -> String? {
        if name.hasPrefix("board:") {
            return moodboard.describeReference(name)
        }
        if name.hasPrefix("vault:") {
            return vaultReferenceDescriber?(name)
        }
        guard let id = try? node(named: name), let record = graph.snapshot.nodes[id] else { return nil }
        var parts = ["kind=\(record.kind)"]
        if case .string(let file)? = record.params["file"] { parts.append("file=\(file)") }
        if let shader = panes[id] as? ShaderNode, let err = shader.errorText { parts.append("error=\(err)") }
        return parts.joined(separator: ", ")
    }

    /// `Cmd+Shift+A`: insert a concise `@<pane>` context summary into the active terminal
    /// (and focus it) so the user or running CLI agent can act on the selected pane.
    func sendContextToAgent() {
        guard let target = selectedTag ?? focused, let name = nodeName(target) else { return }
        var pieces = ["@\(name)"]
        if let summary = describeNodeForAgent(name) { pieces.append("(\(summary))") }
        if let editor = editors[target] {
            let tv = editor.textView
            let sel = tv.selectedRange()
            if sel.length > 0, let snippet = (tv.string as NSString).substring(with: sel).split(separator: "\n").first {
                pieces.append("selection: \(snippet)")
            }
        } else if let text = terminal(target)?.session.selectedText(), !text.isEmpty {
            if let snippet = text.split(separator: "\n").first { pieces.append("selection: \(snippet)") }
        }
        let payload = pieces.joined(separator: " ") + " "
        let dest = lastTerminal.flatMap { terminal($0) != nil ? $0 : nil }
            ?? paneLayout?.panes.first(where: { terminal($0) != nil })
        if let dest, let session = terminal(dest)?.session {
            if minimized.contains(dest) { try? setMinimized(dest, false) }
            focused = dest
            session.paste(payload)
            needsPresent = true
        } else {
            _ = try? startAgent(config.agentsDefault, prompt: payload, folder: nil)
        }
    }

    /// `Cmd+Shift+K`: open the inline prompt bar in the active CodeEditor (opening a shader's
    /// code pane first if needed), then pass its prompt to the terminal/agent with a snapshot.
    func askAgentInEditor() {
        if let focused, let editor = editors[focused] {
            editor.togglePrompt()
            return
        }
        if let file = focusedShaderFile, let name = try? openCode(path: file), let id = try? node(named: name) {
            editors[id]?.togglePrompt()
        }
    }

    func sendEditorPromptToAgent(editorId: NodeID, url: URL, instruction: String) {
        if config.agentsAutoSnapshot, let shader = shaderShowing(url) {
            _ = takeSnapshot(shader.id, reason: "before agent edit")
        }
        var locationNote = ""
        if let tv = editors[editorId]?.textView {
            let sel = tv.selectedRange()
            let nsText = tv.string as NSString
            let prefix = nsText.substring(to: min(sel.location, nsText.length))
            let lineNum = prefix.split(separator: "\n", omittingEmptySubsequences: false).count
            locationNote = " at line \(lineNum)"
            if sel.length > 0 {
                let snippet = nsText.substring(with: NSRange(location: sel.location, length: min(sel.length, 400)))
                locationNote += " (selected: `\(snippet)`)"
            }
        }
        let errorNote = shaderShowing(url)?.errorText.map { " Current error: \($0)." } ?? ""
        let raw = "In \(url.path)\(locationNote): \(instruction).\(errorNote)"
        let prompt = expandAgentReferences(raw, selected: nodeName(editorId) ?? focused.flatMap(nodeName), describe: describeNodeForAgent)
        let dest = lastTerminal.flatMap { terminal($0) != nil ? $0 : nil }
            ?? paneLayout?.panes.first(where: { terminal($0) != nil })
        if let dest, let session = terminal(dest)?.session {
            if minimized.contains(dest) { try? setMinimized(dest, false) }
            focused = dest
            session.paste(prompt)
            needsPresent = true
        } else {
            _ = try? startAgent(config.agentsDefault, prompt: prompt, folder: url.deletingLastPathComponent().path)
        }
    }

    /// `krm move`: the same as dragging a pane.
    func movePane(named name: String, to other: String, side: String) throws {
        guard let where_ = PaneLayout.Side(rawValue: side) else {
            throw CommandError("side must be one of " + PaneLayout.Side.allCases.map(\.rawValue).joined(separator: ", "))
        }
        try place(try node(named: name), beside: try node(named: other), side: where_)
    }

    /// Multi-row chip layout for minimized panes so overflow chips wrap instead of clipping off-screen.
    func chipLayout() -> (stripHeight: CGFloat, rects: [(id: NodeID, rect: CGRect)]) {
        let sized: [(id: NodeID, w: CGFloat, h: CGFloat)] = minimized.compactMap { id in
            guard let label = labels[id] else { return nil }
            return (id, CGFloat(label.normal.width), CGFloat(label.normal.height))
        }
        guard !sized.isEmpty else { return (0, []) }
        let scale = window?.backingScaleFactor ?? 2
        let margin = 8 * scale
        let gap: CGFloat = 8
        let canvasW = max(canvasPixels.width, margin * 2 + 1)
        var x = margin
        var rowYOffset: CGFloat = gap
        var rowMaxH: CGFloat = 0
        var placed: [(id: NodeID, x: CGFloat, yOffset: CGFloat, w: CGFloat, h: CGFloat)] = []
        for item in sized {
            let chipW = min(item.w, max(16, canvasW - 2 * margin))
            if x > margin && x + chipW + margin > canvasW {
                rowYOffset += rowMaxH + gap
                x = margin
                rowMaxH = 0
            }
            placed.append((item.id, x, rowYOffset, chipW, item.h))
            x += chipW + gap
            rowMaxH = max(rowMaxH, item.h)
        }
        let stripHeight = rowYOffset + rowMaxH + gap
        let stripTop = max(canvasPixels.height - stripHeight, 1)
        let rects = placed.map { (id: $0.id, rect: CGRect(x: $0.x, y: stripTop + $0.yOffset, width: $0.w, height: $0.h)) }
        return (stripHeight, rects)
    }

    /// The chips of minimized panes, wrapped in the strip under the layout.
    func chipRects() -> [(id: NodeID, rect: CGRect)] { chipLayout().rects }

    func tagRect(_ label: MTLTexture, in frame: CGRect, reservedRight: CGFloat = 0) -> CGRect {
        let scale = window?.backingScaleFactor ?? 2
        let margin: CGFloat = 6 * scale
        let available = max(16, frame.width - 2 * margin - reservedRight)
        let fit = min(1, available / CGFloat(label.width))
        let h = CGFloat(label.height) * fit
        let y: CGFloat
        if config.paneStyle == .header {
            y = frame.minY + (headerBarHeight - h) / 2
        } else {
            y = frame.minY + 4 * scale
        }
        return CGRect(x: frame.minX + margin, y: y,
                      width: CGFloat(label.width) * fit, height: h)
    }

    func nameTagRect(_ label: MTLTexture, in frame: CGRect) -> CGRect {
        let reserved = cornerRects(in: frame).map { frame.maxX - $0.rect.minX }.max() ?? 0
        return tagRect(label, in: frame, reservedRight: reserved)
    }

    // Stored state for CanvasView+ShowAndCues.swift
    var showDeck = ShowDeckState()
    var controlSurface = ControlSurfaceState()
    var showModeState = ShowModeState()
    var showModeNotice = ""
    var renderedFrameCount = 0
    var deckProgramOnOutput = false
    var deckClips: [String: ClipNode] = [:]
    var deckProgramMix: MixNode?
    var deckPreviewMix: MixNode?
    var onDeckChanged: (() -> Void)?
    var cueStack = CueStackState()
    var timeline = TimelineState()
    var lastTimelineTick: CFTimeInterval?
    var lastTimelineTrackValues: [String: Double] = [:]
    var lastTimelineNamedValues: [String: Double] = [:]
    /// Bus addresses manually adjusted in the Inspector so Timeline playback won't fight the slider
    /// until the user records a keyframe or scrubs/restarts playback.
    var timelineManualOverrides: Set<String> = []
    var isReloadingWorkspace = false
    var moodboard = MoodboardState()
    var onWorkspaceThemeLoaded: ((StudioWorkspace.ThemeState) -> Void)?
    var onWorkspaceLensLoaded: ((KramaLens) -> Void)?
    var onGraphAction: (() -> Void)?

    // MARK: Drag and drop (from the search panel, Finder, or any app that drags files)

    func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
        WebPaneView.droppedFileURLs(from: info)
    }

    @discardableResult
    func handleDroppedFileURLs(_ files: [URL], atWindowPoint windowPoint: NSPoint) -> Bool {
        let done = drop(files, atPixel: canvasPixel(convert(windowPoint, from: nil)),
                        typePaths: dropTypesPaths(optionHeld: NSEvent.modifierFlags.contains(.option)))
        window?.makeFirstResponder(self)  // the keyboard goes back to the terminal after a drop
        return done
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { droppedFiles(sender).isEmpty ? [] : .copy }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { droppedFiles(sender).isEmpty ? [] : .copy }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !droppedFiles(sender).isEmpty }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedFiles(sender)
        guard !files.isEmpty else { return false }
        return handleDroppedFileURLs(files, atWindowPoint: sender.draggingLocation)
    }

    /// Whether a drop types paths (the default) or opens previews, from `[drop] action` in
    /// config.toml; holding Option does the other one.
    func dropTypesPaths(optionHeld: Bool) -> Bool { (config.dropAction == .path) != optionHeld }

    /// Type text at the focused terminal's prompt (or the first terminal's), as a paste,
    /// without pressing Enter. False when no terminal is open.
    @discardableResult
    func typeIntoTerminal(_ text: String) -> Bool {
        guard let session = (focused.flatMap(terminal) ?? paneLayout?.panes.lazy.compactMap(terminal).first)?.session else { return false }
        session.paste(text)
        return true
    }

    /// Dropped files: either their paths are typed into the terminal under the pointer (or
    /// the focused one), quoted for the shell, without pressing Enter; or images, video and
    /// audio open as previews, and only files Krama cannot show get their path typed.
    @discardableResult
    func drop(_ files: [URL], atPixel pixel: CGPoint, typePaths: Bool) -> Bool {
        if showModeState.isActive { return false }
        var paths: [String] = []
        for url in files {
            if !typePaths, Self.previewKind(for: url) != nil {
                do {
                    _ = try preview(path: url.path)
                    continue
                } catch {
                    showModeNotice = (error as? CommandError)?.message ?? "\(error)"
                    _ = try? openCode(path: url.path)
                    needsPresent = true
                    continue
                }
            }
            paths.append(shellQuoted(url.path))
        }
        guard !paths.isEmpty else { return true }
        guard let session = (hit(pixel).flatMap { terminal($0.pane) } ?? focused.flatMap(terminal))?.session else { return false }
        session.paste(paths.joined(separator: " ") + " ")
        return true
    }

    func opacity(_ id: NodeID) -> Double {
        if isNodeOwnedParam(id, ParamSpec.opacity.name) { return 1 }
        if case .float(let v)? = paramValue(id, ParamSpec.opacity.name) { return v }
        return 1
    }

    /// Every node on the canvas, in pane order.
    func listNodes() -> JSONValue {
        .array(allPanes.compactMap { id in
            guard let record = graph.snapshot.nodes[id] else { return nil }
            var entry: [String: JSONValue] = ["name": .string(record.name), "kind": .string(record.kind), "focused": .bool(id == focused),
                                          "minimized": .bool(minimized.contains(id))]
            if case .string(let file)? = record.params["file"] { entry["file"] = .string(file) }
            if let ending = Self.fileEnding(record) { entry["type"] = .string(ending) }
            return .object(entry)
        })
    }

    func remove(named name: String) throws {
        if showModeState.isActive {
            throw CommandError("cannot remove panes while Show Mode is active")
        }
        let id = try node(named: name)
        if editors[id]?.edited == true {
            throw CommandError("\(name) has unsaved changes: Cmd+S in it saves them; its ✕ clicked twice drops them")
        }
        closePane(id)
    }

    // Stored state for CanvasView+CodeEditors.swift
    var editors: [NodeID: CodeEditor] = [:]
    var focusedShaderFile: String? { focused.flatMap { (panes[$0] as? ShaderNode)?.url.path } }
    var focusedEditableFile: String? { focusedShaderFile ?? focusedDocumentFile }

    // Stored state for CanvasView+Undo.swift
    var settingsUndo = SettingsUndo()
    var canUndoSettings: Bool { settingsUndo.canUndo }
    var canRedoSettings: Bool { settingsUndo.canRedo }

    // MARK: Layout and drawing

    override func layout() {
        super.layout()
        fitToView()
    }

    var canvasPixels: CGSize { convertToBacking(bounds).size }
    /// Where panes are tiled: the canvas less the strip of minimized panes' chips at the bottom.
    var layoutArea: CGRect {
        let strip = chipLayout().stripHeight
        return CGRect(x: 0, y: 0, width: canvasPixels.width, height: max(canvasPixels.height - strip, 1))
    }

    /// Each pane's outer layout slot in canvas pixels, origin top-left.
    func paneFrames() -> [NodeID: CGRect] {
        paneLayout?.frames(in: layoutArea, evenSplits: !config.resizableSplits) ?? [:]
    }

    var headerBarHeight: CGFloat { 24 * (window?.backingScaleFactor ?? 2) }
    var paneGutter: CGFloat { 2.5 * (window?.backingScaleFactor ?? 2) }

    /// Inset every slot into a recessed tile over the dark chassis gutter (Option 1A).
    func tileFrame(for rawFrame: CGRect) -> CGRect {
        let g = paneGutter
        guard rawFrame.width > g * 2 + 16, rawFrame.height > g * 2 + 16 else { return rawFrame }
        return rawFrame.insetBy(dx: g, dy: g)
    }

    /// Content body inside a tile: strips the 24pt header bar in Header Bars mode (3A).
    func bodyFrame(for tile: CGRect) -> CGRect {
        guard config.paneStyle == .header else { return tile }
        let h = min(headerBarHeight, max(0, tile.height - 8))
        return CGRect(x: tile.minX, y: tile.minY + h, width: tile.width, height: max(1, tile.height - h))
    }

    func tileFrames() -> [NodeID: CGRect] {
        paneFrames().mapValues(tileFrame(for:))
    }

    func bodyFrames() -> [NodeID: CGRect] {
        tileFrames().mapValues(bodyFrame(for:))
    }

    // MARK: Dragging the line between panes

    /// The divider being dragged, if any.
    var draggingDivider: PaneLayout.Divider?

    /// The divider within a few points of a canvas pixel, when splits are resizable.
    func divider(at pixel: CGPoint) -> PaneLayout.Divider? {
        guard config.resizableSplits, let layout = paneLayout else { return nil }
        let reach = 5 * (window?.backingScaleFactor ?? 2)
        return layout.dividers(in: layoutArea).first { d in
            let along = d.sideBySide ? pixel.y : pixel.x, across = d.sideBySide ? pixel.x : pixel.y
            let span = d.sideBySide ? d.area.minY...d.area.maxY : d.area.minX...d.area.maxX
            return span.contains(along) && abs(across - d.position) <= reach
        }
    }

    func drag(_ d: PaneLayout.Divider, to pixel: CGPoint) {
        let ratio = d.sideBySide ? (pixel.x - d.area.minX) / d.area.width : (pixel.y - d.area.minY) / d.area.height
        paneLayout = paneLayout?.settingRatio(Double(ratio), at: d.path)
        fitToView()
        window?.invalidateCursorRects(for: self)
    }

    /// Resize arrows over each divider while splits are resizable in Workbench.
    override func resetCursorRects() {
        guard patchbayState.activeLens != .patchbay, patchbayState.activeLens != .board, patchbayState.activeLens != .stage3d,
              config.resizableSplits, let layout = paneLayout, let window else { return }
        let scale = window.backingScaleFactor, h = bounds.height
        for d in layout.dividers(in: layoutArea) {
            // Canvas pixels (top-left origin) to view points (bottom-left origin).
            let rect = d.sideBySide
                ? NSRect(x: d.position / scale - 4, y: h - d.area.maxY / scale, width: 8, height: d.area.height / scale)
                : NSRect(x: d.area.minX / scale, y: h - d.position / scale - 4, width: d.area.width / scale, height: 8)
            addCursorRect(rect, cursor: d.sideBySide ? .resizeLeftRight : .resizeUpDown)
        }
    }

    func fitToView() {
        let pixels = canvasPixels
        guard pixels.width >= 1, pixels.height >= 1 else { return }
        window?.invalidateCursorRects(for: self)
        metalLayer.backgroundColor = CGColor(red: clear.red, green: clear.green, blue: clear.blue, alpha: 1)
        metalLayer.drawableSize = pixels
        let frames = bodyFrames()
        for (id, editor) in editors { editor.view.isHidden = (patchbayState.activeLens == .patchbay || patchbayState.activeLens == .board || patchbayState.activeLens == .stage3d) || frames[id] == nil }  // minimized or non-Workbench lens
        let shaderScale = min(max(config.renderScale, 0.25), 1.0)
        let fixedShader = config.fixedShaderPixelSize
        for (id, frame) in frames {
            try? terminal(id)?.setPixelSize(width: Int(frame.width), height: Int(frame.height))
            (panes[id] as? DocumentNode)?.setPixelSize(width: Int(frame.width), height: Int(frame.height),
                                                        scale: window?.backingScaleFactor ?? 2)
            let shaderW = fixedShader.map { CGFloat($0.width) } ?? frame.width
            let shaderH = fixedShader.map { CGFloat($0.height) } ?? frame.height
            (panes[id] as? ShaderNode)?.setPixelSize(width: max(1, Int((shaderW * shaderScale).rounded())),
                                                     height: max(1, Int((shaderH * shaderScale).rounded())))
            (panes[id] as? ClipNode)?.setPixelSize(width: max(1, Int((shaderW * shaderScale).rounded())),
                                                   height: max(1, Int((shaderH * shaderScale).rounded())))
            (panes[id] as? MixNode)?.setPixelSize(width: max(1, Int((shaderW * shaderScale).rounded())),
                                                  height: max(1, Int((shaderH * shaderScale).rounded())))
            (panes[id] as? SurfaceNode)?.setPixelSize(width: max(64, Int((shaderW * shaderScale).rounded())),
                                                      height: max(64, Int((shaderH * shaderScale).rounded())))
            (panes[id] as? Model3DNode)?.setPixelSize(width: max(64, Int((shaderW * shaderScale).rounded())),
                                                      height: max(64, Int((shaderH * shaderScale).rounded())))
            if let editor = editors[id] {  // view points, origin bottom-left
                let scale = window?.backingScaleFactor ?? 2
                let top = config.paneStyle == .header ? 0 : CGFloat((labels[id]?.normal.height ?? 0) + 16)
                editor.place(NSRect(x: frame.minX / scale, y: bounds.height - frame.maxY / scale,
                                    width: frame.width / scale, height: max(frame.height - top, 0) / scale))
            }
            if let web = panes[id] as? WebNode {
                let scale = window?.backingScaleFactor ?? 2
                let top = config.paneStyle == .header ? 0 : CGFloat((labels[id]?.normal.height ?? 0) + 16)
                web.paneView.place(in: NSRect(x: frame.minX / scale, y: bounds.height - frame.maxY / scale,
                                              width: frame.width / scale, height: max(frame.height - top, 0) / scale))
            }
        }
        syncWorkbenchEditorVisibility()
        if let fixedShader {
            let sw = max(1, Int((CGFloat(fixedShader.width) * shaderScale).rounded()))
            let sh = max(1, Int((CGFloat(fixedShader.height) * shaderScale).rounded()))
            for id in minimized { (panes[id] as? ShaderNode)?.setPixelSize(width: sw, height: sh) }
        }
        needsPresent = true
    }

    /// What the canvas shows this frame: recessed tiles over chassis gutters, header bars or
    /// floating pills, category borders, media/terminal textures, and minimized dock chips.
    func placements(canvasWidth: Int, canvasHeight: Int) -> [Placement] {
        let w = CGFloat(canvasWidth), h = CGFloat(canvasHeight)
        let scale = window?.backingScaleFactor ?? 2
        let tiles = tileFrames()
        let bodies = tiles.mapValues(bodyFrame(for:))
        func quad(_ r: CGRect, _ texture: MTLTexture, transparent: Bool = false) -> Placement {
            var p = Placement(texture: texture, rect: CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h))
            p.transparent = transparent
            return p
        }

        // 1. Tier-2 surface fill inside every tile so terminals/docs read cleanly over tier-1 gutters.
        let tileFills: [Placement] = chrome.map { c in tiles.values.map { quad($0, c.surfaceFill) } } ?? []

        // 2. Live node textures inside each tile's body frame.
        let media: [Placement] = bodies.compactMap { id, frame in
            let displayNode: CanvasNode? = {
                if patchbayState.bypassed.contains(id),
                   let wire = graph.snapshot.wires.first(where: { $0.to == id }),
                   let up = panes[wire.from] {
                    return up
                }
                return panes[id]
            }()
            guard let texture = displayNode?.outputTexture else { return nil }
            var size = CGSize(width: texture.width, height: texture.height)
            var origin = frame.origin
            let turns = (Int(text(id, "rotate")) ?? 0) / 90
            if terminal(id) == nil {
                if turns % 2 == 1 { size = CGSize(width: size.height, height: size.width) }  // turned on its side
                let scaleFactor: CGFloat
                switch editors[id] != nil ? "fill" : text(id, "fit") {  // behind code, the shader covers the pane
                case "fill": scaleFactor = max(frame.width / size.width, frame.height / size.height)
                case "actual": scaleFactor = 1
                case "stretch": scaleFactor = 0
                default: scaleFactor = min(frame.width / size.width, frame.height / size.height)
                }
                size = scaleFactor == 0 ? frame.size : CGSize(width: size.width * scaleFactor, height: size.height * scaleFactor)
                origin = CGPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)  // centred
            }
            var placement = Placement(texture: texture,
                                      rect: CGRect(x: origin.x / w, y: origin.y / h, width: size.width / w, height: size.height / h),
                                      alpha: Float(opacity(id)) * (terminal(id) != nil && id != focused && panes.count > 1 ? 0.65 : 1)
                                        * (editors[id] != nil ? 0.4 : 1))
            let alphaMode = displayNode?.outputAlphaMode ?? .opaque
            placement.transparent = alphaMode != .opaque
            placement.straightAlpha = alphaMode == .straight
            placement.quarterTurns = turns
            placement.mirror = flag(id, "mirror")
            placement.upsideDown = flag(id, "flip")
            placement.adjust = colorAdjust(id)
            placement.clip = CGRect(x: frame.minX / w, y: frame.minY / h, width: frame.width / w, height: frame.height / h)
            return placement
        }

        // 3. Header bars (3A) or floating pill corner capsules (3B) + tile/focus borders (2B/2A).
        var lines: [Placement] = []
        if let c = chrome {
            let t1 = max(1, scale)
            let stripeT = max(2, 2.5 * scale)
            for (id, tile) in tiles {
                let isFocused = (id == focused)
                let kind = graph.snapshot.nodes[id]?.kind ?? "document"
                let catPair = c.category[categoryBucket(for: kind)]
                if config.paneStyle == .header {
                    let barH = min(headerBarHeight, max(0, tile.height - 8))
                    if barH > 0 {
                        let bar = CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: barH)
                        lines.append(quad(bar, isFocused ? c.headerFocused : c.headerNormal))
                        // Top semantic stripe: full category accent when .full (2B), subtle line / focus accent when .dots (2A).
                        let topTex: MTLTexture
                        if config.nodeColorMode == .full, let catPair {
                            topTex = isFocused ? catPair.solid : catPair.soft
                        } else {
                            topTex = isFocused ? c.focus : c.separator
                        }
                        lines.append(quad(CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: stripeT), topTex, transparent: true))
                        lines.append(quad(CGRect(x: tile.minX, y: tile.minY + barH - t1, width: tile.width, height: t1), c.separator))
                    }
                }
                // 1px outer frame around every tile so dark-on-dark tiles separate cleanly.
                lines += [
                    CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: t1),
                    CGRect(x: tile.minX, y: tile.maxY - t1, width: tile.width, height: t1),
                    CGRect(x: tile.minX, y: tile.minY, width: t1, height: tile.height),
                    CGRect(x: tile.maxX - t1, y: tile.minY, width: t1, height: tile.height)
                ].map { quad($0, c.tileBorder, transparent: true) }
            }

            if tiles.count > 1, let id = focused, let f = tiles[id] {
                let kind = graph.snapshot.nodes[id]?.kind ?? "document"
                let focusTex = (config.nodeColorMode == .full ? c.category[categoryBucket(for: kind)]?.solid : nil) ?? c.focus
                let t = t1 * 2
                lines += [
                    CGRect(x: f.minX, y: f.minY, width: f.width, height: t),
                    CGRect(x: f.minX, y: f.maxY - t, width: f.width, height: t),
                    CGRect(x: f.minX, y: f.minY, width: t, height: f.height),
                    CGRect(x: f.maxX - t, y: f.minY, width: t, height: f.height)
                ].map { quad($0, focusTex) }
            }
        }

        // 4. Name tags (in header bar for 3A, or floating dark-glass pills for 3B).
        let tags: [Placement] = tiles.compactMap { id, tile in
            guard let label = labels[id] else { return nil }
            if config.hoverChromeOnly, config.paneStyle != .header, id != selectedTag, soloed?.id != id,
               !(hoverPixel.map { tile.contains($0) } ?? false) {
                return nil
            }
            let texture = id == selectedTag ? label.selected : label.normal
            let rect = nameTagRect(texture, in: tile)
            return quad(rect, texture, transparent: true)
        }

        // 5. Errors and live status badges anchored cleanly at the bottom of body frame.
        func bottomBadge(_ texture: MTLTexture?, in frame: CGRect) -> Placement? {
            guard let texture else { return nil }
            var rect = tagRect(texture, in: frame)
            rect.origin.y = frame.maxY - rect.height - 6 * scale
            return quad(rect, texture, transparent: true)
        }
        let errors: [Placement] = bodies.compactMap { id, frame in
            if let shader = panes[id] as? ShaderNode {
                if errorLabels[id]?.revision != shader.errorRevision {
                    errorLabels[id] = (shader.errorRevision, shader.errorText.flatMap {
                        try? makeLabelTexture("⚠︎ " + $0, context: context, scale: scale,
                                              background: nil, textColor: (1, 0.42, 0.42), shadow: labelShadow)
                    })
                }
                return bottomBadge(errorLabels[id]?.texture, in: frame)
            }
            if let statusNode = panes[id] as? StatusBadgeProviding {
                let text = statusNode.statusBadge ?? ""
                if statusLabels[id]?.text != text {
                    statusLabels[id] = (text, text.isEmpty ? nil : (try? makeLabelTexture(
                        text, context: context, scale: scale,
                        background: nil, textColor: (1.0, 0.80, 0.35), shadow: labelShadow)))
                }
                return bottomBadge(statusLabels[id]?.texture, in: frame)
            }
            return nil
        }

        // 6. Corner window buttons (and dark-glass pill capsule behind them in 3B mode).
        let topStrip = 36 * scale
        var cornerPills: [Placement] = []
        let corners: [Placement] = tiles.flatMap { id, tile in
            let pointerInPane = hoverPixel.map { tile.contains($0) } ?? false
            let pointerInTopBand = pointerInPane && (hoverPixel.map { $0.y <= tile.minY + topStrip } ?? false)
            let isTerminal = terminal(id) != nil
            let items = cornerRects(in: tile)
            var visibleCount = 0
            var minX = CGFloat.greatestFiniteMagnitude, maxX: CGFloat = 0
            var minY = CGFloat.greatestFiniteMagnitude, maxY: CGFloat = 0
            let placed = items.compactMap { item -> Placement? in
                let isSoloed = (item.button == .solo && soloed?.id == id)
                let isHovered = hoverPixel.map { item.rect.contains($0) } ?? false
                if config.hoverChromeOnly && !isSoloed && !pointerInPane && !isHovered { return nil }
                let texture = (isSoloed || isHovered) ? (cornerAccentTextures[item.button] ?? cornerTextures[item.button]) : cornerTextures[item.button]
                guard let texture else { return nil }
                visibleCount += 1
                minX = min(minX, item.rect.minX); maxX = max(maxX, item.rect.maxX)
                minY = min(minY, item.rect.minY); maxY = max(maxY, item.rect.maxY)
                var p = quad(item.rect, texture, transparent: true)
                if isTerminal && config.paneStyle != .header && !isSoloed && !pointerInTopBand && !isHovered {
                    p.alpha = 0.28
                }
                return p
            }
            if config.paneStyle == .pills, visibleCount > 0, let pillTex = chrome?.cornerPill {
                let padX = 3 * scale
                let box = CGRect(x: minX - padX, y: minY - scale, width: (maxX - minX) + 2 * padX, height: (maxY - minY) + 2 * scale)
                var bg = quad(box, pillTex, transparent: true)
                if isTerminal && !pointerInTopBand && soloed?.id != id { bg.alpha = 0.35 }
                cornerPills.append(bg)
            }
            return placed
        }

        // 7. Drag-and-drop highlight outline.
        var dropLines: [Placement] = []
        if let place = dropTarget, let focusLine = chrome?.focus {
            let t = 2 * max(1, scale)
            var r: CGRect?
            if place.toStrip {
                r = CGRect(x: 0, y: layoutArea.maxY, width: w, height: h - layoutArea.maxY)
            } else if let target = place.target, let f = tiles[target], let side = place.side {
                switch side {
                case .left: r = CGRect(x: f.minX, y: f.minY, width: f.width / 2, height: f.height)
                case .right: r = CGRect(x: f.midX, y: f.minY, width: f.width / 2, height: f.height)
                case .top: r = CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height / 2)
                case .bottom: r = CGRect(x: f.minX, y: f.midY, width: f.width, height: f.height / 2)
                case .swap: r = f
                }
            }
            if let r {
                dropLines = [CGRect(x: r.minX, y: r.minY, width: r.width, height: t), CGRect(x: r.minX, y: r.maxY - t, width: r.width, height: t),
                             CGRect(x: r.minX, y: r.minY, width: t, height: r.height), CGRect(x: r.maxX - t, y: r.minY, width: t, height: r.height)]
                    .map { quad($0, focusLine) }
            }
        }

        // 8. Minimized panes strip along the bottom.
        var chips: [Placement] = chipRects().compactMap { item in labels[item.id].map { quad(item.rect, $0.normal, transparent: true) } }
        if !chips.isEmpty, let line = chrome?.separator {
            let y = layoutArea.maxY, t = max(1, scale)
            chips.append(quad(CGRect(x: 0, y: y - t / 2, width: w, height: t), line))
        }
        return tileFills + media + lines + cornerPills + tags + errors + corners + chips + dropLines
    }

    /// Pictures of panes wired into shaders, with the pane's own picture settings applied.
    var adjustedPictures: [NodeID: MTLTexture] = [:]

    /// What a shader input receives from a pane: its picture with its brightness, contrast,
    /// saturation, hue, invert, tint, flip, mirror and rotate applied, as seen on screen. The
    /// untouched picture when none of them is changed. Opacity and fit only place the pane.
    func adjustedPicture(_ id: NodeID, fromPort: String? = nil, forDownstreamWire: Bool = false, _ commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        if patchbayState.bypassed.contains(id),
           let wire = graph.snapshot.wires.first(where: { $0.to == id }) {
            return adjustedPicture(wire.from, fromPort: wire.fromPort, forDownstreamWire: forDownstreamWire, commandBuffer)
        }
        if forDownstreamWire, let monitor = panes[id] as? MonitorNode {
            return monitor.passThroughTexture ?? monitor.outputTexture
        }
        if let fromPort, fromPort != "out", let multi = panes[id] as? MultiOutputTextureNode {
            return multi.outputTexture(forPort: fromPort)
        }
        guard let texture = panes[id]?.outputTexture else { return nil }
        let turns = (Int(text(id, "rotate")) ?? 0) / 90, adjust = colorAdjust(id)
        let mirror = flag(id, "mirror"), upsideDown = flag(id, "flip")
        guard adjust != ColorAdjust() || turns != 0 || mirror || upsideDown else { adjustedPictures[id] = nil; return texture }
        let (width, height) = turns % 2 == 1 ? (texture.height, texture.width) : (texture.width, texture.height)
        if adjustedPictures[id]?.width != width || adjustedPictures[id]?.height != height {
            adjustedPictures[id] = try? context.makeTarget(width: width, height: height)
        }
        guard let target = adjustedPictures[id] else { return texture }
        var placement = Placement(texture: texture)  // the whole target
        let alphaMode = panes[id]?.outputAlphaMode ?? .opaque
        placement.transparent = alphaMode != .opaque
        placement.straightAlpha = alphaMode == .straight
        placement.quarterTurns = turns
        placement.mirror = mirror
        placement.upsideDown = upsideDown
        placement.adjust = adjust
        compositor.draw([placement], into: target, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: alphaMode == .opaque ? 1 : 0), commandBuffer: commandBuffer)
        return target
    }

    /// Feeds the exact upstream data payload into a universal `MonitorNode` while preserving
    /// untouched pass-through texture and geometry references for downstream consumers.
    func updateMonitorNode(
        _ monitor: MonitorNode,
        id: NodeID,
        snapshot: GraphSnapshot,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let inWire = snapshot.wires.first(where: { $0.to == id && $0.toPort == "in" }) else {
            monitor.setPassThroughGeometry(nil, revision: 0)
            monitor.updatePayload(.empty)
            return
        }
        // Unwrap chained monitors to inspect the originating upstream node & port cleanly.
        var srcID = inWire.from
        var srcPort = inWire.fromPort
        var hops = 0
        while panes[srcID] is MonitorNode && hops < 8,
              let up = snapshot.wires.first(where: { $0.to == srcID && $0.toPort == "in" }) {
            srcID = up.from
            srcPort = up.fromPort
            hops += 1
        }
        guard let srcRec = snapshot.nodes[srcID] else {
            monitor.setPassThroughGeometry(nil, revision: 0)
            monitor.updatePayload(.empty)
            return
        }
        let srcName = srcRec.name
        let srcKind = srcRec.kind
        let outPort = srcRec.outputs.first(where: { $0.name == srcPort })
        let outType = outPort?.type
        let srcPane = panes[srcID]

        // Preserve 3D geometry pass-through whenever the upstream node provides geometry.
        if let geoProvider = srcPane as? GeometryProvidingNode {
            monitor.setPassThroughGeometry(geoProvider.outputGeometry, revision: geoProvider.outputGeometryRevision)
        } else {
            monitor.setPassThroughGeometry(nil, revision: 0)
        }

        // 1. Live Audio nodes (AudioNode / AudioBandsNode)
        if let audio = srcPane as? AudioNode {
            let sigs = audio.signals
            let rms = Double(sigs["rms"] ?? 0)
            let bands: [(String, Double)] = ["sub", "bass", "mid", "high", "rms"].compactMap { key in
                sigs[key].map { (key, Double($0)) }
            }
            if outType == .signal && srcPort != "rms" {
                let val = Double(sigs[srcPort] ?? sigs["rms"] ?? 0)
                monitor.updatePayload(.signal(
                    sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                    value: val, allPorts: bands
                ))
            } else {
                monitor.updatePayload(.audio(
                    sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                    rms: rms, bands: bands
                ))
            }
            return
        }
        if let bandsNode = srcPane as? AudioBandsNode {
            let vals = bandsNode.signalValues()
            let orderedKeys = ["sub", "bass", "mid", "high", "energy", "beat", "onset"]
            let ordered: [(String, Double)] = orderedKeys.compactMap { k in vals[k].map { (k, $0) } }
            if srcPort == "out" || srcPort == "energy" {
                monitor.updatePayload(.audio(
                    sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                    rms: vals["energy"] ?? bandsNode.primarySignalValue, bands: ordered
                ))
            } else {
                let v = vals[srcPort] ?? bandsNode.primarySignalValue
                monitor.updatePayload(.signal(
                    sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                    value: v, allPorts: ordered
                ))
            }
            return
        }

        // 2. 1D Spreads (`spread`, `random` spread, `audio-bands` spread, etc.)
        if let spread = signalEngine.spreads[srcID], !spread.values.isEmpty,
           (outType == .data || srcKind == "spread" || srcPort == "spread") {
            monitor.updatePayload(.spread(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                values: spread.values
            ))
            return
        }

        // 3. Structured Text / CSV / JSON Data (`data-table`, `http`, `pd`, `mlx`, `agent`, `cam3d`, `mat3d`, `light3d`, `env3d`)
        if let rawPreview = signalEngine.dataPreviews[srcID], !rawPreview.isEmpty,
           (outType == .data || srcKind == "data-table" || srcKind == "http" || srcKind == "pd" || srcKind == "mlx" || srcKind == "agent") {
            let isCSV = srcKind == "data-table" || (srcKind != "mlx" && srcKind != "agent" && rawPreview.contains(",") && !rawPreview.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") && !rawPreview.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("["))
            let rows: [[String]]? = isCSV
                ? rawPreview.split(whereSeparator: \.isNewline).prefix(32).map { line in
                    line.split(separator: ",", omittingEmptySubsequences: false).map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                }
                : nil
            let label = srcKind == "http" ? "HTTP JSON" : (srcKind == "mlx" ? "MLX AI" : (srcKind == "agent" ? "AGENT AI" : (isCSV ? "CSV TABLE" : "DATA")))
            monitor.updatePayload(.data(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                formatLabel: label, rawText: rawPreview, tableRows: rows
            ))
            return
        }

        // 4. 3D Geometry stream (`geo` / `GeometryProvidingNode` / `SplatNode` / `RaymarchNode` / `Merge3DNode`)
        if outType == .geometry, let geoProvider = srcPane as? GeometryProvidingNode {
            let scene = geoProvider.outputGeometry
            var fields: [(String, String)] = [
                ("format", scene.formatLabel.isEmpty ? srcKind.uppercased() : scene.formatLabel),
                ("materials", "\(scene.materials.count)"),
                ("revision", "#\(geoProvider.outputGeometryRevision)"),
            ]
            if !scene.layerNames.isEmpty {
                fields.append(("layers", scene.layerNames.prefix(4).joined(separator: ", ")))
            }
            let instances = (srcPane as? Model3DNode)?.totalRequestedInstanceCount ?? 1
            let sampleVerts: [MonitorVertexRow] = scene.vertices.prefix(16).enumerated().map { idx, v in
                MonitorVertexRow(
                    index: idx,
                    position: SIMD3<Float>(v.position.x, v.position.y, v.position.z),
                    normal: SIMD3<Float>(v.normal.x, v.normal.y, v.normal.z),
                    uv: v.uv
                )
            }
            monitor.updatePayload(.geometry(
                sourceName: srcName,
                sourceKind: srcKind,
                portName: srcPort,
                vertices: scene.vertexCount,
                triangles: scene.triangleCount,
                instances: max(1, instances),
                submeshes: scene.submeshes.count,
                boundsMin: scene.minBounds,
                boundsMax: scene.maxBounds,
                fields: fields,
                sampleVertices: sampleVerts
            ))
            return
        }

        // 5. Scene descriptor `.data` ports (`cam3d`, `mat3d`, `pointmat`, `light3d`, `env3d`)
        if outType == .data, let pane = srcPane {
            let formatParam: (ParamValue) -> String = { v in
                switch v {
                case .float(let f): String(format: "%.3f", f)
                case .int(let i): "\(i)"
                case .bool(let b): b ? "true" : "false"
                case .string(let s): s
                }
            }
            let rows: [[String]] = [["PARAMETER", "VALUE"]] + pane.paramSpecs.prefix(20).compactMap { spec in
                guard let val = pane.paramValue(spec.name) else { return nil }
                return [spec.name, formatParam(val)]
            }
            let raw = rows.dropFirst().map { "\($0[0]): \($0[1])" }.joined(separator: "\n")
            monitor.updatePayload(.data(
                sourceName: srcName,
                sourceKind: srcKind,
                portName: srcPort,
                formatLabel: "\(srcKind.uppercased()) DESCRIPTOR",
                rawText: raw,
                tableRows: rows
            ))
            return
        }

        // 6. Scalar / Multi-port Signal nodes (`lfo`, `clock`, `math`, `vision`, `noise`, `ramp`, etc.)
        if outType == .signal
            || (outType == nil && signalEngine.outputs[srcID] != nil)
            || (srcPane == nil && signalEngine.outputs[srcID] != nil) {
            let value = signalEngine.outputValue(for: srcID, port: srcPort)
                ?? (srcPane as? VisionTrackerNode)?.signalValues()[srcPort]
                ?? (srcPane as? NoiseNode)?.signalValue
                ?? (srcPane as? RampNode)?.signalValue
                ?? (srcPane as? WebNode)?.emittedSignals[srcPort]
                ?? 0.0
            var allPorts: [(String, Double)] = []
            if let dict = signalEngine.portOutputs[srcID], !dict.isEmpty {
                allPorts = dict.sorted { $0.key < $1.key }
            } else if let vis = srcPane as? VisionTrackerNode {
                allPorts = vis.signalValues().sorted { $0.key < $1.key }
            } else {
                for p in srcRec.outputs where p.type == .signal {
                    if let v = signalEngine.outputValue(for: srcID, port: p.name) {
                        allPorts.append((p.name, v))
                    }
                }
            }
            if allPorts.isEmpty {
                allPorts = [(srcPort, value)]
            }
            monitor.updatePayload(.signal(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                value: value, allPorts: allPorts
            ))
            return
        }

        // 7. Live GPU Texture stream (`camera-in`, `shader`, `video`, `image`, `render3d`, `blur`, `mix`, etc.)
        if let tex = adjustedPicture(srcID, fromPort: srcPort, forDownstreamWire: true, commandBuffer) {
            monitor.updatePayload(.texture(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                texture: tex
            ))
            return
        }

        // Fallback: if a spread or signal exists even on an untyped port, show it; otherwise empty.
        if let spread = signalEngine.spreads[srcID], !spread.values.isEmpty {
            monitor.updatePayload(.spread(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                values: spread.values
            ))
        } else if let v = signalEngine.outputValue(for: srcID, port: srcPort) {
            monitor.updatePayload(.signal(
                sourceName: srcName, sourceKind: srcKind, portName: srcPort,
                value: v, allPorts: [(srcPort, v)]
            ))
        } else {
            monitor.updatePayload(.empty)
        }
    }

    func renderNodes(_ commandBuffer: MTLCommandBuffer) {
        let snapshot = graph.snapshot
        let audioNode = allPanes.lazy.compactMap { self.panes[$0] as? AudioNode }.first
        let displacedSourceIDs: Set<NodeID> = Set(snapshot.wires.compactMap { wire in
            guard wire.toPort == "geometry" else { return nil }
            if let disp = panes[wire.to] as? Displace3DNode, disp.visible { return wire.from }
            if let rm = panes[wire.to] as? RaymarchNode, rm.visible { return wire.from }
            return nil
        })
        let stageModels = allPanes.compactMap { id -> Model3DNode? in
            guard !displacedSourceIDs.contains(id) else { return nil }
            return panes[id] as? Model3DNode
        }
        let stageSplats = allPanes.compactMap { panes[$0] as? SplatNode }
        let stageRaymarches = allPanes.compactMap { panes[$0] as? RaymarchNode }
        let lightNodes = allPanes.compactMap { panes[$0] as? Light3DNode }
        let envNode = allPanes.compactMap { panes[$0] as? Environment3DNode }.first
        var lightRevision: UInt64 = UInt64(lightNodes.count) &* 31
        for l in lightNodes { lightRevision = lightRevision &* 131 &+ l.stageRevision }
        let envRevision: UInt64 = envNode?.stageRevision ?? 0
        var renderedThisFrame: Set<NodeID> = []
        // Sync Camera 3D look-at targets & turntable before Render3DNode reads camera descriptors this frame.
        let nowStep = CACurrentMediaTime()
        if patchbayState.activeLens != .stage3d && stage3DLiveCamera.turntable && abs(stage3DLiveCamera.turntableSpeed) > 0.01 {
            let dt = min(max(nowStep - stage3DLiveCameraLastStep, 0), 0.1)
            stage3DLiveCamera.orbitBy(deltaYaw: stage3DLiveCamera.turntableSpeed * dt, deltaPitch: 0)
            stage3DLiveCameraRevision &+= 1
        }
        stage3DLiveCameraLastStep = nowStep
        for cid in allPanes {
            if let camNode = panes[cid] as? Camera3DNode {
                camNode.syncMasterClock(delta: isDeterministicClockMode ? masterClock.deltaSeconds : nil)
                camNode.stepTurntableIfNeeded()
                syncCamera3DTargets(camNode, id: cid, snapshot: snapshot)
            }
        }
        func collectWiredGeometries(into nodeID: NodeID, port: String) -> (models: [Model3DNode], splats: [SplatNode], raymarches: [RaymarchNode], hasAnyWire: Bool) {
            let wires = snapshot.wires
                .filter { $0.to == nodeID && $0.toPort == port }
                .sorted { $0.from.raw.uuidString < $1.from.raw.uuidString }
            guard !wires.isEmpty else { return ([], [], [], false) }
            var models: [Model3DNode] = []
            var splats: [SplatNode] = []
            var raymarches: [RaymarchNode] = []
            var seenModels: Set<NodeID> = []
            var seenSplats: Set<NodeID> = []
            var seenRaymarches: Set<NodeID> = []
            var seenMerges: Set<NodeID> = []
            for wire in wires {
                var srcID = wire.from
                var hops = 0
                while panes[srcID] is MonitorNode && hops < 8,
                      let up = snapshot.wires.first(where: { $0.to == srcID && $0.toPort == "in" }) {
                    srcID = up.from
                    hops += 1
                }
                if let merge = panes[srcID] as? Merge3DNode {
                    guard seenMerges.insert(srcID).inserted, merge.visible else { continue }
                    for m in merge.mergedModels where seenModels.insert(m.id).inserted { models.append(m) }
                    for s in merge.mergedSplats where seenSplats.insert(s.id).inserted { splats.append(s) }
                    for r in merge.mergedRaymarches where seenRaymarches.insert(r.id).inserted { raymarches.append(r) }
                } else if let model = panes[srcID] as? Model3DNode {
                    if seenModels.insert(model.id).inserted { models.append(model) }
                } else if let splat = panes[srcID] as? SplatNode {
                    if seenSplats.insert(splat.id).inserted { splats.append(splat) }
                } else if let rm = panes[srcID] as? RaymarchNode {
                    if seenRaymarches.insert(rm.id).inserted { raymarches.append(rm) }
                }
            }
            return (models, splats, raymarches, true)
        }
        // Upstream nodes come first in this order, so a wired picture or geometry is this frame's.
        for id in snapshot.evaluationOrder(for: allPanes) {
            if let disp3d = panes[id] as? Displace3DNode {
                disp3d.setAudioFFT(audioNode?.fftTexture)
            }
            if let trail3d = panes[id] as? Trail3DNode {
                let targetWire = snapshot.wires.first { $0.to == id && $0.toPort == "target" }
                if let tw = targetWire {
                    if let p = panes[tw.from] as? Particles3DNode {
                        trail3d.setTargetParticles(p)
                        trail3d.setTargetTransform(position: p.worldPosition)
                    } else if let m = panes[tw.from] as? Model3DNode {
                        trail3d.setTargetParticles(nil)
                        trail3d.setTargetTransform(position: m.worldPosition)
                    } else if let r = panes[tw.from] as? RaymarchNode {
                        trail3d.setTargetParticles(nil)
                        trail3d.setTargetTransform(position: r.worldPosition)
                    } else {
                        trail3d.setTargetParticles(nil)
                        trail3d.setTargetTransform(position: nil)
                    }
                } else {
                    trail3d.setTargetParticles(nil)
                    trail3d.setTargetTransform(position: nil)
                }
                trail3d.stepTrail(on: commandBuffer)
            }
            if let mergeNode = panes[id] as? Merge3DNode {
                let collected = collectWiredGeometries(into: id, port: "geometry")
                mergeNode.setMergedInputs(models: collected.models, splats: collected.splats, raymarches: collected.raymarches)
            }
            if let geoConsumer = panes[id] as? GeometryInputNode, !(geoConsumer is Render3DNode) {
                var geos: [String: (scene: ModelSceneData, revision: UInt64)] = [:]
                for wire in snapshot.wires where wire.to == id {
                    if let port = snapshot.nodes[id]?.inputs.first(where: { $0.name == wire.toPort }), port.type == .geometry,
                       let provider = panes[wire.from] as? GeometryProvidingNode {
                        geos[wire.toPort] = (provider.outputGeometry, provider.outputGeometryRevision)
                    }
                }
                geoConsumer.setGeometryInputs(geos)
            }
            if let disp3d = panes[id] as? Displace3DNode {
                disp3d.stepDisplacement(on: commandBuffer)
            }
            if let model = panes[id] as? Model3DNode {
                let matWire = snapshot.wires.first { $0.to == id && $0.toPort == "material" }
                model.materialOverride = matWire.flatMap { (panes[$0.from] as? Material3DNode)?.descriptor }
                model.pointMaterialOverride = matWire.flatMap { (panes[$0.from] as? PointMaterialNode)?.descriptor }
            }
            if let renderNode = panes[id] as? Render3DNode {
                let collected = collectWiredGeometries(into: id, port: "geometry")
                renderNode.setWiredGeometries(
                    models: collected.models,
                    splats: collected.splats,
                    raymarches: collected.raymarches,
                    hasWiredGeometry: collected.hasAnyWire
                )
                let matWire = snapshot.wires.first { $0.to == id && $0.toPort == "material" }
                let matDesc = matWire.flatMap { (panes[$0.from] as? Material3DNode)?.descriptor }
                renderNode.setMaterialOverride(matDesc)
                let wiredOutPorts = Set(snapshot.wires.filter { $0.from == id }.map(\.fromPort))
                renderNode.setWiredOutputPorts(wiredOutPorts)
                syncRender3DCameras(renderNode, id: id, snapshot: snapshot)
                renderNode.setSceneContext(
                    models: stageModels,
                    splats: stageSplats,
                    raymarches: stageRaymarches,
                    lights: lightNodes.map(\.descriptor),
                    lightRevision: lightRevision,
                    environment: envNode?.descriptor,
                    envRevision: envRevision
                )
            }
            if let consumer = panes[id] as? TextureInputNode {
                if deckProgramOnOutput, consumer is OutputNode { continue }
                var textures: [String: MTLTexture] = [:]
                for wire in snapshot.wires where wire.to == id {
                    if let port = snapshot.nodes[id]?.inputs.first(where: { $0.name == wire.toPort }), port.type != .texture { continue }
                    textures[wire.toPort] = adjustedPicture(wire.from, fromPort: wire.fromPort, forDownstreamWire: true, commandBuffer)
                }
                consumer.setInputs(textures)
                let upstreamRendered = snapshot.wires.contains(where: { $0.to == id && renderedThisFrame.contains($0.from) })
                if let mix = consumer as? MixNode, upstreamRendered { mix.markDirty() }
                if let blend = consumer as? BlendNode, upstreamRendered { blend.markDirty() }
                if let fb = consumer as? FeedbackNode, upstreamRendered { fb.markDirty() }
                if let xf = consumer as? Transform2DNode, upstreamRendered { xf.markDirty() }
                if let lvl = consumer as? LevelNode, upstreamRendered { lvl.markDirty() }
                if let blur = consumer as? BlurNode, upstreamRendered { blur.markDirty() }
                if let sw = consumer as? SwitchNode, upstreamRendered { sw.markDirty() }
                if let disp = consumer as? DisplaceNode, upstreamRendered { disp.markDirty() }
                if let edge = consumer as? EdgeNode, upstreamRendered { edge.markDirty() }
                if let outline = consumer as? OutlineNode, upstreamRendered { outline.markDirty() }
                if let key = consumer as? KeyNode, upstreamRendered { key.markDirty() }
                if let lut = consumer as? LUTNode, upstreamRendered { lut.markDirty() }
                if let mask = consumer as? MaskNode, upstreamRendered { mask.markDirty() }
                if let stage = consumer as? StageNode, upstreamRendered { stage.markDirty() }
                if let matNode = consumer as? Material3DNode, upstreamRendered { matNode.markDirty() }
                if let pointMatNode = consumer as? PointMaterialNode, upstreamRendered { pointMatNode.markDirty() }
                if let lightNode = consumer as? Light3DNode, upstreamRendered { lightNode.markDirty() }
                if let env = consumer as? Environment3DNode, upstreamRendered { env.markDirty() }
                if let renderNode = consumer as? Render3DNode, upstreamRendered { renderNode.markDirty() }
                if let ramp = consumer as? RampNode,
                   snapshot.wires.contains(where: { $0.to == id && $0.toPort == "in" && renderedThisFrame.contains($0.from) }) {
                    ramp.markDirty()
                }
            }
            if let shader = panes[id] as? ShaderNode {
                shader.setAudio(wave: audioNode?.waveTexture, fft: audioNode?.fftTexture)
                shader.syncMasterClock(delta: masterClock.deltaSeconds, playing: masterClock.isPlaying, resetRevision: masterClock.resetRevision)
            }
            if let render3d = panes[id] as? Render3DNode {
                render3d.syncMasterClock(delta: isDeterministicClockMode ? masterClock.deltaSeconds : nil)
            }
            if let particles = panes[id] as? Particles3DNode {
                particles.syncMasterClock(
                    delta: isDeterministicClockMode ? masterClock.deltaSeconds : nil,
                    playing: masterClock.isPlaying,
                    resetRevision: masterClock.resetRevision
                )
            }
            if let cam3d = panes[id] as? Camera3DNode {
                cam3d.syncMasterClock(delta: isDeterministicClockMode ? masterClock.deltaSeconds : nil)
            }
            if let group = panes[id] as? GroupNode {
                group.setMemberOutput(groupTailTexture(for: group))
            }
            if let passNode = panes[id] as? PassNode {
                if !stageModels.isEmpty { passNode.setStageModels(stageModels) }
            }
            if let monitor = panes[id] as? MonitorNode {
                updateMonitorNode(monitor, id: id, snapshot: snapshot, commandBuffer: commandBuffer)
            }
            if let pane = panes[id] {
                if patchbayState.frozen.contains(id) { continue }
                if patchbayState.bypassed.contains(id) && pane is TextureInputNode { continue }
                let isMinimizedPreview = !isDeterministicClockMode && config.pauseMinimizedPreviews && minimized.contains(id)
                    && !(pane is TerminalNode || pane is OutputNode || pane is SyphonOutNode || pane is NDIOutNode)
                let hasActiveConsumer = isDeterministicClockMode
                    || flag(id, "publish_syphon")
                    || snapshot.wires.contains(where: { $0.from == id })
                    || recorder?.nodeID == id
                    || offlineRecordingNodeID == id
                let blackoutOnly = !isDeterministicClockMode
                    && config.outputPauseUpstreamOnBlackout
                    && isOutputBlackout
                    && !(paneLayout?.panes.contains(id) ?? false)
                    && !flag(id, "publish_syphon")
                    && recorder?.nodeID != id
                if (isMinimizedPreview && !hasActiveConsumer) || blackoutOnly {
                    continue
                }
                // In the dedicated 3D Stage lens, `Stage3DRenderer` renders all 3D models directly;
                // skip redundant standalone pane renders unless a downstream wire, Syphon, or recorder reads it.
                if patchbayState.activeLens == .stage3d && pane is Model3DNode && !hasActiveConsumer {
                    continue
                }
                if pane.needsRender { renderedThisFrame.insert(id) }
                let t0 = CACurrentMediaTime()
                pane.render(commandBuffer)
                measurements.add("node:\(id.raw.uuidString)", CACurrentMediaTime() - t0)
                if flag(id, "publish_syphon"), let tex = pane.outputTexture {
                    let serverTitle = "\(config.syphonServerPrefix) - \(snapshot.nodes[id]?.name ?? id.raw.uuidString)"
                    let pub = syphonPublishers[id] ?? {
                        let created = SyphonPublisher(name: serverTitle, context: context)
                        syphonPublishers[id] = created
                        return created
                    }()
                    pub.updateName(serverTitle)
                    pub.publish(texture: tex, on: commandBuffer)
                } else if let pub = syphonPublishers.removeValue(forKey: id) {
                    pub.stop()
                }
            }
        }
        lastRenderedNodeIDs = renderedThisFrame
    }

    struct ActiveRecording {
        let writer: VideoRecorder
        let nodeID: NodeID?
        let finalURL: URL
        let tempVideoURL: URL?
        let audioSource: (url: URL, startSeconds: Double)?
    }

    var recorder: ActiveRecording?
    var recordingCanvasTarget: MTLTexture?
    var isDeterministicClockMode = false
    var offlineRecordingNodeID: NodeID?

    var isRecording: Bool { recorder != nil }
    var recordingInfo: (seconds: Double, target: String) {
        guard let rec = recorder else { return (0, "") }
        return (rec.writer.elapsedSeconds, rec.writer.targetNodeName ?? "canvas")
    }

    private func resolveRecordingDestination(outPath: String?, stem: String, codec: VideoRecordCodec) throws -> URL {
        if let outPath, !outPath.isEmpty {
            let url = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let cleanStem = stem.replacingOccurrences(of: "/", with: "-")
        let folderURL: URL
        if !config.recordFolder.isEmpty {
            folderURL = URL(fileURLWithPath: (config.recordFolder as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } else {
            folderURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
        }
        return folderURL.appendingPathComponent("krama-\(cleanStem)-\(fmt.string(from: Date())).\(codec.fileExtension)")
    }

    private func resolveAudioNode(named audioName: String?) throws -> AudioNode? {
        guard let audioName, !audioName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let aid = try node(named: audioName)
        guard let audioNode = panes[aid] as? AudioNode else {
            throw CommandError("\(graph.snapshot.nodes[aid]?.name ?? audioName) is not an audio node")
        }
        return audioNode
    }

    private func resolveRecordTarget(nodeName: String?) throws -> (id: NodeID?, name: String?, width: Int, height: Int) {
        if let nodeName, !nodeName.isEmpty {
            let id = try node(named: nodeName)
            guard let tex = panes[id]?.outputTexture else {
                throw CommandError("\(graph.snapshot.nodes[id]?.name ?? nodeName) has no picture yet to record")
            }
            return (id, graph.snapshot.nodes[id]?.name ?? nodeName, max(2, tex.width), max(2, tex.height))
        }
        let size = canvasPixels
        return (nil, nil, max(2, Int(size.width)), max(2, Int(size.height)))
    }

    private func resolveCodec(_ codecName: String?) throws -> VideoRecordCodec {
        let raw = (codecName ?? config.recordCodec).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let codec = VideoRecordCodec(rawValue: raw) else {
            throw CommandError("unknown codec '\(raw)'; use prores, prores4444, hevc, or h264")
        }
        return codec
    }

    func startRecording(nodeName: String? = nil, outPath: String? = nil, codecName: String? = nil,
                        fps: Int? = nil, audioName: String? = nil) throws -> JSONValue {
        guard recorder == nil else {
            throw CommandError("recording is already running (\(recorder?.finalURL.lastPathComponent ?? "")); run `krm record --stop` first")
        }
        let codec = try resolveCodec(codecName)
        let target = try resolveRecordTarget(nodeName: nodeName)
        let audioNode = try resolveAudioNode(named: audioName)
        let effectiveFPS = fps.map { max(1, min(240, $0)) } ?? config.recordFPS
        let destination = try resolveRecordingDestination(outPath: outPath, stem: target.name ?? "canvas", codec: codec)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw CommandError("\(destination.path) already exists")
        }

        let tempURL: URL?
        let writeURL: URL
        let audioSource: (url: URL, startSeconds: Double)?
        if let audioNode {
            let tmp = destination.deletingLastPathComponent()
                .appendingPathComponent(".krama-rec-\(UUID().uuidString).\(codec.fileExtension)")
            tempURL = tmp
            writeURL = tmp
            let pos = audioNode.paramValue("position").flatMap { if case .float(let v) = $0 { return v }; return nil } ?? 0
            audioSource = (audioNode.sourceURL, pos)
        } else {
            tempURL = nil
            writeURL = destination
            audioSource = nil
        }

        let writer = try VideoRecorder(url: writeURL, width: target.width, height: target.height,
                                       codec: codec, targetFPS: effectiveFPS, targetNodeName: target.name, context: context)
        recorder = ActiveRecording(writer: writer, nodeID: target.id, finalURL: destination,
                                   tempVideoURL: tempURL, audioSource: audioSource)
        needsPresent = true
        var result: [String: JSONValue] = [
            "recording": .bool(true),
            "target": .string(target.name ?? "canvas"),
            "codec": .string(codec.rawValue),
            "path": .string(destination.path),
            "width": .number(Double(writer.width)),
            "height": .number(Double(writer.height)),
            "fps": .number(Double(effectiveFPS)),
        ]
        if let audioSource {
            result["audio"] = .string(audioSource.url.path)
        }
        return .object(result)
    }

    @discardableResult
    func stopRecording() throws -> JSONValue {
        guard let active = recorder else {
            throw CommandError("no recording is active")
        }
        recorder = nil
        recordingCanvasTarget = nil
        let summary: VideoRecordingSummary
        do {
            summary = try active.writer.stopSync()
        } catch {
            if let tmp = active.tempVideoURL { try? FileManager.default.removeItem(at: tmp) }
            throw error
        }
        if let tempURL = active.tempVideoURL, let audio = active.audioSource {
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try AudioMuxer.mux(
                videoURL: tempURL,
                audioURL: audio.url,
                audioStartSeconds: audio.startSeconds,
                targetDurationSeconds: summary.durationSeconds > 0 ? summary.durationSeconds : nil,
                outputURL: active.finalURL,
                codec: active.writer.codec
            )
        }
        var out: [String: JSONValue] = [
            "recording": .bool(false),
            "path": .string(active.finalURL.path),
            "codec": .string(summary.codec),
            "frames": .number(Double(summary.frames)),
            "dropped_frames": .number(Double(summary.droppedFrames)),
            "duration_seconds": .number((summary.durationSeconds * 100).rounded() / 100),
            "width": .number(Double(summary.width)),
            "height": .number(Double(summary.height)),
        ]
        if let audio = active.audioSource {
            out["audio"] = .string(audio.url.path)
        }
        return .object(out)
    }

    func recordOffline(nodeName: String? = nil, outPath: String? = nil, codecName: String? = nil,
                       fps: Int? = nil, audioName: String? = nil, duration: Double? = nil) throws -> JSONValue {
        guard recorder == nil else {
            throw CommandError("recording is already running (\(recorder?.finalURL.lastPathComponent ?? "")); run `krm record --stop` first")
        }
        let codec = try resolveCodec(codecName)
        let target = try resolveRecordTarget(nodeName: nodeName)
        let audioNode = try resolveAudioNode(named: audioName)
        let effectiveFPS = max(1, min(240, fps ?? (config.recordFPS > 0 ? config.recordFPS : 60)))

        let targetDuration: Double
        if let duration {
            guard duration > 0, duration.isFinite else {
                throw CommandError("--duration must be greater than 0")
            }
            targetDuration = duration
        } else if let audioNode {
            guard audioNode.activeDuration > 0 else {
                throw CommandError("audio node has zero active duration")
            }
            targetDuration = audioNode.activeDuration
        } else {
            throw CommandError("offline recording requires --audio <audioNode> or --duration <seconds>")
        }

        let destination = try resolveRecordingDestination(outPath: outPath, stem: target.name ?? "canvas", codec: codec)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw CommandError("\(destination.path) already exists")
        }

        let tempVideoURL: URL? = audioNode != nil
            ? destination.deletingLastPathComponent().appendingPathComponent(".krama-offline-\(UUID().uuidString).\(codec.fileExtension)")
            : nil
        let writeURL = tempVideoURL ?? destination
        defer {
            if let tmp = tempVideoURL { try? FileManager.default.removeItem(at: tmp) }
        }

        let totalFrames = max(1, Int(ceil(targetDuration * Double(effectiveFPS))))
        let dt = 1.0 / Double(effectiveFPS)

        let writer = try VideoRecorder(url: writeURL, width: target.width, height: target.height,
                                       codec: codec, targetFPS: effectiveFPS, targetNodeName: target.name,
                                       offline: true, context: context)

        let wasPlaying = masterClock.isPlaying
        let prevLastPatchTick = lastPatchTick
        let allAudioNodes = panes.values.compactMap { $0 as? AudioNode }
        for an in allAudioNodes { an.setOfflineMode(true) }
        isDeterministicClockMode = true
        offlineRecordingNodeID = target.id
        defer {
            isDeterministicClockMode = false
            offlineRecordingNodeID = nil
            for an in allAudioNodes { an.setOfflineMode(false) }
            masterClock.isPlaying = wasPlaying
            lastPatchTick = prevLastPatchTick
            recordingCanvasTarget = nil
            needsPresent = true
        }

        masterClock.reset()
        masterClock.isPlaying = true
        patches.resetState()
        smoothedAudio.removeAll()
        if cueStack.currentIndex != nil {
            cueStack.rebaseClock(to: 0)
        }

        func waitForPendingIBL(timeout: TimeInterval) {
            let envNode = allPanes.compactMap { panes[$0] as? Environment3DNode }.first
            let stageModels = allPanes.compactMap { panes[$0] as? Model3DNode }
            let lightNodes = allPanes.compactMap { panes[$0] as? Light3DNode }
            var lightRev: UInt64 = UInt64(lightNodes.count) &* 31
            for l in lightNodes { lightRev = lightRev &* 131 &+ l.stageRevision }
            let renderNodes3D = panes.values.compactMap { $0 as? Render3DNode }
            for rn in renderNodes3D {
                rn.setSceneContext(
                    models: stageModels,
                    lights: lightNodes.map(\.descriptor),
                    lightRevision: lightRev,
                    environment: envNode?.descriptor,
                    envRevision: envNode?.stageRevision ?? 0
                )
                rn.prewarmEnvironment()
            }
            let deadline = Date().addingTimeInterval(timeout)
            while renderNodes3D.contains(where: \.isWaitingForIBL), Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
        }

        waitForPendingIBL(timeout: 3.0)

        for frameIndex in 0..<totalFrames {
            let t = Double(frameIndex) * dt
            if frameIndex > 0 {
                masterClock.step(dt: dt)
            }
            for an in allAudioNodes {
                let paused = an.paramValue("paused") == .bool(true)
                if an === audioNode || !paused {
                    an.sampleForOfflineFrame(atSeconds: t)
                }
            }
            runPatches(deterministicDelta: frameIndex == 0 ? 0 : dt)
            waitForPendingIBL(timeout: 1.0)

            guard let commandBuffer = context.queue.makeCommandBuffer() else {
                throw CommandError("could not create Metal command buffer during offline render")
            }
            renderNodes(commandBuffer)
            stepShowDeck(commandBuffer)

            let frameTexture: MTLTexture
            if let tid = target.id {
                guard let tex = adjustedPicture(tid, commandBuffer) ?? panes[tid]?.outputTexture else {
                    throw CommandError("target node lost its texture at frame \(frameIndex)")
                }
                frameTexture = tex
            } else {
                if recordingCanvasTarget == nil || recordingCanvasTarget?.width != writer.width || recordingCanvasTarget?.height != writer.height {
                    recordingCanvasTarget = try context.makeTarget(width: writer.width, height: writer.height)
                }
                guard let dst = recordingCanvasTarget else {
                    throw CommandError("could not allocate canvas recording texture")
                }
                let recPlacements = placements(canvasWidth: dst.width, canvasHeight: dst.height)
                compositor.draw(recPlacements, into: dst, clear: clear, commandBuffer: commandBuffer)
                frameTexture = dst
            }

            let pts = CMTime(value: Int64(frameIndex), timescale: CMTimeScale(effectiveFPS))
            let enqueueAppend = try writer.encodeOfflineFrame(texture: frameTexture, presentationTime: pts, on: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            enqueueAppend()

            if let failure = writer.failureError {
                throw CommandError("offline recording failed at frame \(frameIndex): \(failure)")
            }
        }

        let endCM = CMTime(value: Int64(totalFrames), timescale: CMTimeScale(effectiveFPS))
        let summary = try writer.stopSync(endSessionAt: endCM)

        if let audioNode, let tempURL = tempVideoURL {
            try AudioMuxer.mux(
                videoURL: tempURL,
                audioURL: audioNode.sourceURL,
                audioStartSeconds: audioNode.activeStartSeconds,
                targetDurationSeconds: targetDuration,
                outputURL: destination,
                codec: codec
            )
        }

        var result: [String: JSONValue] = [
            "recording": .bool(false),
            "offline": .bool(true),
            "target": .string(target.name ?? "canvas"),
            "path": .string(destination.path),
            "codec": .string(summary.codec),
            "fps": .number(Double(effectiveFPS)),
            "frames": .number(Double(summary.frames)),
            "dropped_frames": .number(Double(summary.droppedFrames)),
            "duration_seconds": .number((summary.durationSeconds * 1000).rounded() / 1000),
            "width": .number(Double(summary.width)),
            "height": .number(Double(summary.height)),
        ]
        if let audioNode {
            result["audio"] = .string(audioNode.sourceURL.path)
        }
        return .object(result)
    }

    fileprivate func draw(to drawable: CAMetalDrawable) {
        lastFrameTick = CACurrentMediaTime()
        runPatches()
        let syphonTriggered = hasPendingSyphonClient
        let recording = recorder != nil
        let stageCoversCanvas = patchbayState.activeLens == .stage3d && !recording
        let hasLiveStageCamera = stage3DLiveCamera.turntable && abs(stage3DLiveCamera.turntableSpeed) > 0.01
        let hasLivePane = hasLiveStageCamera || panes.values.contains { pane in
            if stageCoversCanvas && pane is Model3DNode { return false }
            return pane.needsRender
        }
        // Nothing changed: skip the frame entirely, so idle terminals/3D models cost no GPU work.
        guard needsPresent || offscreenRenderedSinceDraw || syphonTriggered || recording || hasActiveDeckActivity || hasActiveCueActivity || hasLivePane,
              let commandBuffer = context.queue.makeCommandBuffer() else {
            skippedDisplayTick = true
            return
        }
        let continuousFrame = !skippedDisplayTick
        skippedDisplayTick = false
        needsPresent = false
        offscreenRenderedSinceDraw = false
        renderNodes(commandBuffer)
        stepShowDeck(commandBuffer)
        if !stageCoversCanvas {
            encodeLiveThumbnails(on: commandBuffer)
            let scenePlacements = placements(canvasWidth: drawable.texture.width, canvasHeight: drawable.texture.height)
            compositor.draw(scenePlacements, into: drawable.texture, clear: clear, commandBuffer: commandBuffer)
        }
        let frameTime = lastFrameTick ?? CACurrentMediaTime()
        if let rec = recorder {
            if let failure = rec.writer.failureError {
                _ = try? stopRecording()
                emit("recording_error", ["path": .string(rec.finalURL.path), "error": .string(failure)])
            } else if let tid = rec.nodeID {
                if let frameTex = adjustedPicture(tid, commandBuffer) ?? panes[tid]?.outputTexture {
                    rec.writer.append(texture: frameTex, timestamp: frameTime, on: commandBuffer)
                }
            } else {
                if recordingCanvasTarget == nil || recordingCanvasTarget?.width != rec.writer.width || recordingCanvasTarget?.height != rec.writer.height {
                    recordingCanvasTarget = try? context.makeTarget(width: rec.writer.width, height: rec.writer.height)
                }
                if let dst = recordingCanvasTarget {
                    let recPlacements = placements(canvasWidth: dst.width, canvasHeight: dst.height)
                    compositor.draw(recPlacements, into: dst, clear: clear, commandBuffer: commandBuffer)
                    rec.writer.append(texture: dst, timestamp: frameTime, on: commandBuffer)
                }
            }
        }
        let arrivals = midiArrivals
        midiArrivals = []
        if !stageCoversCanvas {
            drawable.addPresentedHandler { [weak self] shown in
                let time = shown.presentedTime
                guard time > 0 else { return }  // dropped, never on screen
                Task { @MainActor in self?.framePresented(at: time, continuous: continuousFrame, midiArrivals: arrivals) }
            }
        }
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let gpu = buffer.gpuEndTime - buffer.gpuStartTime
            Task { @MainActor in self?.measurements.add("gpu", gpu) }
        }
        if !stageCoversCanvas {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    // MARK: Measurements (`krm stats`; KRAMA_SPEC.md Phase 3 "done when")

    var measurements = Measurements(limit: 90)
    var lastPresented: CFTimeInterval?
    var skippedDisplayTick = true
    /// Timestamps (`shown.presentedTime`) of frames presented within the last ~1.5 s for live FPS readout.
    var presentedTimes: [CFTimeInterval] = []
    /// When MIDI values used by this frame's patches arrived (media time), until it shows.
    var midiArrivals: [CFTimeInterval] = []
    /// The arrival time of each MIDI control's value already counted.
    var countedMIDI: [String: Date] = [:]

    func framePresented(at time: CFTimeInterval, continuous: Bool, midiArrivals arrivals: [CFTimeInterval]) {
        renderedFrameCount += 1
        presentedTimes.append(time)
        presentedTimes.removeAll { time - $0 > 1.5 }
        // Only genuinely back-to-back presented frames count toward `frame_ms`: idle gaps after skipped ticks are not slow frames.
        if continuous, let last = lastPresented, time - last < 0.25 {
            measurements.add("frame", time - last)
        }
        lastPresented = time
        for arrival in arrivals { measurements.add("knob", time - arrival) }
    }

    /// `krm stats`: frame time, GPU time and knob-to-pixel latency in milliseconds.
    func stats() -> JSONValue {
        var out: [String: JSONValue] = [:]
        for (kind, name) in [("frame", "frame_ms"), ("gpu", "gpu_ms"), ("knob", "midi_to_screen_ms")] {
            guard let s = measurements.summary(kind) else { continue }
            out[name] = .object(["average": .number((s.average * 100).rounded() / 100), "p95": .number((s.p95 * 100).rounded() / 100),
                                 "max": .number((s.max * 100).rounded() / 100), "samples": .number(Double(s.count))])
        }
        return .object(out)
    }

    /// `krm probe [node]`: per-node render and cook timing diagnostics (or all nodes when omitted).
    func probe(_ name: String?) throws -> JSONValue {
        func one(_ id: NodeID) -> [String: JSONValue] {
            let record = graph.snapshot.nodes[id]
            let s = measurements.summary("node:\(id.raw.uuidString)")
            var info: [String: JSONValue] = [
                "name": .string(record?.name ?? ""),
                "kind": .string(record?.kind ?? ""),
                "cook_ms": .number(((s?.average ?? 0) * 100).rounded() / 100),
                "p95_ms": .number(((s?.p95 ?? 0) * 100).rounded() / 100),
                "needs_render": .bool(panes[id]?.needsRender ?? false),
                "minimized": .bool(minimized.contains(id)),
            ]
            if let shader = panes[id] as? ShaderNode {
                info["passes"] = .number(Double(shader.passTargets.count + 1))
                info["error"] = shader.errorText.map(JSONValue.string) ?? .null
            }
            return info
        }
        if let name, !name.isEmpty {
            return .object(one(try node(named: name)))
        }
        return .object([
            "stats": stats(),
            "nodes": .array(allPanes.map { .object(one($0)) }),
        ])
    }

    /// The panes list of the studio layout: every pane, laid out or minimized.
    func paneRows() -> [StudioModel.Pane] {
        let activeOutSources = outputSourceIDs()
        return allPanes.compactMap { id in
            graph.snapshot.nodes[id].map {
                StudioModel.Pane(
                    name: $0.name,
                    kind: $0.kind,
                    selected: id == focused,
                    minimized: minimized.contains(id),
                    soloed: soloed?.id == id,
                    onOutput: activeOutSources.contains(id),
                    hasError: (panes[id] as? ShaderNode)?.errorText != nil,
                    dirty: editors[id]?.edited == true,
                    bypassed: patchbayState.bypassed.contains(id),
                    frozen: patchbayState.frozen.contains(id),
                    pinned: patchbayState.pinnedToGlass.contains(id)
                )
            }
        }
    }

    /// Select a pane from the panes list; a minimized one comes back first.
    func selectPane(named name: String) {
        guard let id = try? node(named: name) else { return }
        if minimized.contains(id) { try? setMinimized(id, false) }
        focused = id
        needsPresent = true
    }

    /// What the status bar shows: the selected pane, pane counts and the timings.
    func fillStatus(_ model: StatusModel) {
        model.selected = focused.flatMap { graph.snapshot.nodes[$0]?.name } ?? ""
        model.panes = allPanes.count
        model.minimized = minimized.count
        model.patchesCount = patches.patches.count
        model.learningTarget = learner?.target
        model.studioToolbarVisible = config.studioLayout
        let now = CACurrentMediaTime()
        let recent = presentedTimes.filter { now - $0 <= 1.0 }
        let recentlyActive = (recent.last.map { now - $0 <= 0.35 } ?? false)
        let hasAnimatedNode = panes.values.contains { $0.needsRender } || recorder != nil || hasActiveDeckActivity || hasActiveCueActivity
        if recentlyActive && (recent.count >= 4 || (hasAnimatedNode && recent.count >= 2)),
           let first = recent.first, let last = recent.last, (last - first) > 0.05 {
            let rate = Double(recent.count - 1) / (last - first)
            let clampedFPS = min(max(rate, 1), Double(config.targetFPS))
            model.fps = clampedFPS
            model.frameMs = 1000.0 / clampedFPS
        } else {
            model.fps = nil
            model.frameMs = nil
        }
        model.gpuMs = measurements.summary("gpu")?.average
        model.midiMs = measurements.summary("knob")?.average
        model.bpm = bpm
        let rec = recordingInfo
        model.isRecording = isRecording
        model.recordingSeconds = rec.seconds
        model.recordingTarget = rec.target
        model.showMode = showModeState.isActive
        model.isKiosk = showModeState.isKiosk
        model.watchdogNote = showModeNotice
        fillLevel(model)
    }

    /// The status bar's level meter: the first sound pane's level, read from the bus and
    /// shown in decibels from −60 to 0 dB, as meters do (a plain RMS of ordinary sound is
    /// about 0.1 to 0.3, which would barely fill the bar). Display only: the bus is unchanged.
    func fillLevel(_ model: StatusModel) {
        let level = firstAudioName.flatMap { name in
            busValue("/audio/\(name)/rms").map { rms in (name: name, value: min(max((20 * log10(max(rms, 1e-6)) + 60) / 60, 0), 1)) }
        }
        if level?.name != model.level?.name || level?.value != model.level?.value { model.level = level }
    }

    /// The timings as one line.
    var statsLine: String {
        var parts: [String] = []
        if let s = measurements.summary("frame") { parts.append(String(format: "Frame %.1f ms", s.average)) }
        if let s = measurements.summary("gpu") { parts.append(String(format: "GPU %.1f ms", s.average)) }
        if let s = measurements.summary("knob") { parts.append(String(format: "MIDI to screen %.0f ms", s.average)) }
        return parts.joined(separator: " · ")
    }

    /// Debug: the same nodes and placements drawn to an offscreen canvas and saved.
    func saveSnapshot(to url: URL) throws {
        let size = metalLayer.drawableSize
        let canvas = try context.makeTarget(width: Int(size.width), height: Int(size.height))
        guard let commandBuffer = context.queue.makeCommandBuffer() else { return }
        renderNodes(commandBuffer)
        compositor.draw(placements(canvasWidth: canvas.width, canvasHeight: canvas.height),
                        into: canvas, clear: clear, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        try writePNG(canvas, to: url)
    }

    // MARK: Keyboard

    static let specialKeys: [UInt16: KeyInput.Key] = [
        36: .enter, 76: .enter, 48: .tab, 51: .backspace, 53: .escape, 117: .delete, 49: .space,
        123: .left, 124: .right, 125: .down, 126: .up, 115: .home, 119: .end, 116: .pageUp, 121: .pageDown,
        122: .function(1), 120: .function(2), 99: .function(3), 118: .function(4), 96: .function(5), 97: .function(6),
        98: .function(7), 100: .function(8), 101: .function(9), 109: .function(10), 103: .function(11), 111: .function(12),
    ]

    /// Text the input method committed during the current key press.
    var committed = ""
    var handlingKey = false
    /// Text being composed (see `TerminalNode.preedit`).
    fileprivate var markedText = "" { didSet { focused.flatMap { terminal($0) }?.preedit = markedText } }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, !event.modifierFlags.contains(.command) {
            let allowSpaceCue = showModeState.isActive
                ? (config.cueSpaceTrigger == "always" || config.cueSpaceTrigger == "show_mode")
                : (config.cueSpaceTrigger == "always" && focused.flatMap(terminal) == nil)
            if allowSpaceCue {
                _ = cueNext()
                return
            }
        }
        if showModeState.isActive {
            if !event.modifierFlags.contains(.command) {
                showModeNotice = "Terminal read-only in Show Mode — use Cue/Deck or ⇧⌘↩"
            }
            return
        }
        guard let session = focusedSession else { return }
        // Command combinations belong to the app's menu; one that reaches here has no
        // menu item, and is not sent to the shell.
        guard !event.modifierFlags.contains(.command) else { return }

        // Let the system's input methods see the key first: dead keys (Option+E then E),
        // press-and-hold accents and CJK input all arrive through NSTextInputClient below.
        let wasComposing = !markedText.isEmpty
        committed = ""
        handlingKey = true
        interpretKeyEvents([event])
        handlingKey = false

        if !markedText.isEmpty { return }                       // still composing: nothing to send yet
        if wasComposing || (!committed.isEmpty && committed != event.characters) {
            session.send(text: committed)                       // a composed result, or the key
            return                                              // only ended the composition
        }

        // An ordinary key: encode it for the program's keyboard mode.
        var modifiers: KeyInput.Modifiers = []
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }

        let key = Self.specialKeys[event.keyCode]
            ?? event.charactersIgnoringModifiers?.first.map { KeyInput.Key.character($0) } ?? .unidentified
        // Only real text is passed as text: not control codes, not AppKit's private-use
        // codes for arrows and function keys.
        let produced = event.characters ?? ""
        let isText = !produced.isEmpty && produced.unicodeScalars.allSatisfy {
            $0.value >= 32 && $0.value != 127 && !(0xF700...0xF8FF).contains($0.value)
        }
        session.key(KeyInput(key, modifiers: modifiers, text: isText ? produced : nil))
    }

    @objc func paste(_ sender: Any?) {
        if showModeState.isActive {
            showModeNotice = "Terminal read-only in Show Mode"
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        focusedSession?.paste(text)
    }

    /// What Cmd+C copies: a selected name tag, else the focused terminal's selection.
    func textToCopy() -> String? {
        if let id = selectedTag, let name = graph.snapshot.nodes[id]?.name { return name }
        return focusedSession?.selectedText()
    }

    @objc func copy(_ sender: Any?) {
        guard let text = textToCopy(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func selectAll(_ sender: Any?) { focusedSession?.selectAll() }

    // MARK: Mouse

    /// A point in view coordinates as canvas pixels, origin top-left.
    func canvasPixel(_ point: NSPoint) -> CGPoint {
        let p = convertToBacking(point)
        return CGPoint(x: p.x, y: canvasPixels.height - p.y)
    }

    /// The pane under a canvas pixel and the cell inside it (clamped to the pane's grid).
    func hit(_ pixel: CGPoint, pane only: NodeID? = nil) -> (pane: NodeID, cell: (x: Int, y: Int))? {
        guard let atlas else { return nil }
        for (id, frame) in bodyFrames() where only == nil ? frame.contains(pixel) : id == only {
            guard let session = terminal(id)?.session else { continue }
            let x = Int((pixel.x - frame.minX) / CGFloat(atlas.cellWidth))
            let y = Int((pixel.y - frame.minY) / CGFloat(atlas.cellHeight))
            return (id, (min(max(x, 0), session.cols - 1), min(max(y, 0), session.rows - 1)))
        }
        return nil
    }

    /// The corner button or chip being pressed: it acts if the button is released on it.
    var pressedButton: (id: NodeID, button: CornerButton?)?
    /// The corner button at a pixel, or a minimized pane's chip (button nil).
    func button(at pixel: CGPoint) -> (id: NodeID, button: CornerButton?)? {
        if let chip = chipRects().first(where: { $0.rect.contains(pixel) }) { return (chip.id, nil) }
        for (id, frame) in tileFrames() {
            if let hit = cornerRects(in: frame).first(where: { $0.rect.contains(pixel) }) { return (id, hit.button) }
        }
        return nil
    }

    /// The pane that received the current button press, and whether that press went to the
    /// program (mouse reporting) or to text selection.
    var pressed: (pane: NodeID, forwarded: Bool)?

    func mouseInput(_ action: MouseInput.Action, _ button: MouseInput.Button, _ pixel: CGPoint, in id: NodeID) -> MouseInput? {
        guard let frame = bodyFrames()[id] else { return nil }
        return MouseInput(action, button, x: Float(pixel.x - frame.minX), y: Float(pixel.y - frame.minY))
    }

    /// One pointer event at a canvas pixel. A press focuses the pane under it. If the
    /// program in that pane asked for the mouse (vim, htop, tmux) the event goes to the
    /// program; otherwise the left button selects text: 1 click starts a drag selection,
    /// 2 select the word, 3 the line. Holding Shift always selects.
    ///
    /// shortcut: movement with no button held is not reported, so hover effects in
    /// programs that ask for all motion do not work. Add an NSTrackingArea when needed.
    func shaderMouse(_ id: NodeID, at pixel: CGPoint) -> SIMD2<Float>? {
        guard let frame = bodyFrames()[id], frame.width > 0, frame.height > 0 else { return nil }
        let x = Float(min(max(pixel.x - frame.minX, 0), frame.width))
        let y = Float(min(max(frame.maxY - pixel.y, 0), frame.height))
        return SIMD2(x, y)
    }

    func pointer(_ action: MouseInput.Action, _ button: MouseInput.Button, atPixel pixel: CGPoint,
                 count: Int = 1, shift: Bool = false, option: Bool = false) {
        let tiles = tileFrames()
        switch action {
        case .press:
            // ⌥ held: drag this pane (any kind, terminals too) to a new place.
            if button == .left, option, let id = tiles.first(where: { $0.value.contains(pixel) })?.key {
                paneDrag = (id, pixel, false)
                return
            }
            // On a divider: double-click resets to 50/50, single press drags it.
            if button == .left, let d = divider(at: pixel) {
                if count == 2 {
                    paneLayout = paneLayout?.settingRatio(0.5, at: d.path)
                    fitToView()
                    return
                }
                draggingDivider = d
                return
            }
            // The × in a pane's corner closes it on release, like any button (the last pane
            // quits, as Cmd+W does). Single clicks only: after a close the next pane's × can sit
            // under the pointer, and a double-click's second press must not close that one too.
            if button == .left, let hit = self.button(at: pixel) {
                pressedButton = (count == 1 || hit.button == nil) ? hit : nil
                if hit.button == nil { paneDrag = (hit.id, pixel, false) }  // a chip can be dragged onto a pane
                return
            }
            // A left click (or the start of a drag) on a name tag selects the whole name for
            // Cmd+C. Keyboard focus stays put, so Cmd+V pastes it straight into the shell.
            let tag = button != .left ? nil : tiles.first { id, frame in
                labels[id].map { nameTagRect($0.normal, in: frame).contains(pixel) } ?? false
            }?.key
            if selectedTag != tag { selectedTag = tag; needsPresent = true }
            if let tag { paneDrag = (tag, pixel, false); return }  // the name tag is also the handle to drag the pane
            if button == .left, config.paneStyle == .header,
               let headerPane = tiles.first(where: { $0.value.contains(pixel) && pixel.y <= $0.value.minY + headerBarHeight })?.key {
                if focused != headerPane { focused = headerPane; needsPresent = true }
                paneDrag = (headerPane, pixel, false)
                return
            }
            guard let (id, cell) = hit(pixel), let session = terminal(id)?.session else {
                // A preview: clicking it focuses it, so Cmd+W closes it. Typing still goes
                // to the terminal that had the keyboard. Left click/drag on a shader drives iMouse / k.mouse.
                if let id = tiles.first(where: { $0.value.contains(pixel) })?.key {
                    if focused != id {
                        focused = id
                        needsPresent = true
                    }
                    if button == .left, let surface = panes[id] as? SurfaceNode,
                       let frame = bodyFrames()[id], frame.width > 0, frame.height > 0 {
                        let norm = Vec2D(Double((pixel.x - frame.minX) / frame.width),
                                         Double((pixel.y - frame.minY) / frame.height))
                        if let handle = surface.hitHandle(at: norm) {
                            surfaceDrag = (id, handle)
                            surface.dragHandle(handle, to: norm, snap: shift)
                            needsPresent = true
                            return
                        }
                    }
                    if button == .left, let shader = panes[id] as? ShaderNode, editors[id] == nil,
                       let pos = shaderMouse(id, at: pixel) {
                        shaderDrag = (id, pos)
                        shader.mouse = SIMD4(pos.x, pos.y, pos.x, pos.y)
                        needsPresent = true
                    } else if (button == .left || button == .middle), panes[id] is Model3DNode {
                        modelDrag = (id, pixel, button == .middle || shift || option)
                    }
                }
                return
            }
            focused = id
            needsPresent = true
            if session.wantsMouse && !shift {
                pressed = (id, true)
                if let input = mouseInput(.press, button, pixel, in: id) { session.mouse(input) }
            } else if button == .left {
                pressed = (id, false)
                switch count {
                case 2: session.selectWord(at: cell)
                case 3...: session.selectLine(at: cell)
                default:
                    session.clearSelection()
                    dragAnchor = (id, cell)
                }
            }
        case .motion:
            if let d = draggingDivider { drag(d, to: pixel); return }
            if let drag = surfaceDrag, let surface = panes[drag.id] as? SurfaceNode,
               let frame = bodyFrames()[drag.id], frame.width > 0, frame.height > 0 {
                let norm = Vec2D(Double((pixel.x - frame.minX) / frame.width),
                                 Double((pixel.y - frame.minY) / frame.height))
                surface.dragHandle(drag.handle, to: norm, snap: shift)
                needsPresent = true
                return
            }
            if let drag = shaderDrag, let shader = panes[drag.id] as? ShaderNode, let pos = shaderMouse(drag.id, at: pixel) {
                shader.mouse = SIMD4(pos.x, pos.y, drag.start.x, drag.start.y)
                needsPresent = true
                return
            }
            if let drag = modelDrag, let model = panes[drag.id] as? Model3DNode {
                let scale = Double(window?.backingScaleFactor ?? 2)
                let dx = Double(pixel.x - drag.lastPixel.x) / scale
                let dy = Double(pixel.y - drag.lastPixel.y) / scale
                if drag.pan || shift {
                    model.panBy(deltaX: dx, deltaY: dy)
                } else {
                    model.orbitBy(deltaYaw: dx * 0.45, deltaPitch: dy * 0.45)
                }
                modelDrag = (drag.id, pixel, drag.pan)
                needsPresent = true
                return
            }
            if var moving = paneDrag {
                if !moving.active, hypot(pixel.x - moving.start.x, pixel.y - moving.start.y) > 6 * (window?.backingScaleFactor ?? 2) {
                    moving.active = true
                    pressedButton = nil  // a chip being dragged is not a click
                    paneDrag = moving
                }
                if moving.active { dropTarget = drop(at: pixel, moving: moving.id); needsPresent = true }
                return
            }
            guard let pressed, let session = terminal(pressed.pane)?.session else { return }
            if pressed.forwarded {
                if let input = mouseInput(.motion, button, pixel, in: pressed.pane) { session.mouse(input) }
            } else if let anchor = dragAnchor, let (_, cell) = hit(pixel, pane: anchor.pane) {
                session.select(from: anchor.cell, to: cell)
            }
        case .release:
            if draggingDivider != nil {
                draggingDivider = nil
                emit("layout_changed", ["panes": .array((paneLayout?.panes ?? []).map { nameJSON($0) })])
                return
            }
            if surfaceDrag != nil {
                surfaceDrag = nil
                onGraphAction?()
                return
            }
            if let drag = shaderDrag {
                if let shader = panes[drag.id] as? ShaderNode {
                    shader.mouse.z = -abs(shader.mouse.z)
                    shader.mouse.w = -abs(shader.mouse.w)
                }
                shaderDrag = nil
                return
            }
            if let drag = modelDrag {
                if let model = panes[drag.id] as? Model3DNode {
                    if let yaw = model.paramValue("yaw") { try? graph.setParam(drag.id, "yaw", yaw) }
                    if let pitch = model.paramValue("pitch") { try? graph.setParam(drag.id, "pitch", pitch) }
                }
                modelDrag = nil
                return
            }
            if let moving = paneDrag {
                paneDrag = nil
                if moving.active {
                    finishDrop(moving.id)
                    dropTarget = nil
                    needsPresent = true
                    onGraphAction?()
                    return
                }
            }
            if let pressed = pressedButton {
                pressedButton = nil
                guard let hit = self.button(at: pixel), hit.id == pressed.id, hit.button == pressed.button else { return }
                switch hit.button {
                case .close: closePane(hit.id)
                case .minimize: try? setMinimized(hit.id, true)
                case .solo: try? toggleSolo(hit.id)
                case nil: try? setMinimized(hit.id, false)
                }
                updateHover(pixel)
                onGraphAction?()
                return
            }
            if let pressed, pressed.forwarded, let input = mouseInput(.release, button, pixel, in: pressed.pane) {
                terminal(pressed.pane)?.session.mouse(input)
            }
            pressed = nil
            dragAnchor = nil
        }
    }

    func pointer(_ action: MouseInput.Action, _ button: MouseInput.Button, _ event: NSEvent) {
        pointer(action, button, atPixel: canvasPixel(convert(event.locationInWindow, from: nil)),
                count: event.clickCount, shift: event.modifierFlags.contains(.shift), option: event.modifierFlags.contains(.option))
    }

    var isCanvasInteractive: Bool {
        patchbayState.activeLens != .patchbay && patchbayState.activeLens != .board && patchbayState.activeLens != .stage3d
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isCanvasInteractive else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard isCanvasInteractive else { return }
        if !(window?.firstResponder is CodeTextView) { window?.makeFirstResponder(self) }
        pointer(.press, .left, event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard isCanvasInteractive else { return }
        pointer(.motion, .left, event)
    }
    override func mouseUp(with event: NSEvent) {
        guard isCanvasInteractive else { return }
        pointer(.release, .left, event)
    }
    override func rightMouseDown(with event: NSEvent) {
        guard isCanvasInteractive else { return }
        let pixel = canvasPixel(convert(event.locationInWindow, from: nil))
        if let id = tileFrames().first(where: { $0.value.contains(pixel) })?.key {
            if let term = terminal(id)?.session, term.wantsMouse, !event.modifierFlags.contains(.shift) {
                pointer(.press, .right, event)
                return
            }
            if focused != id { focused = id; needsPresent = true }
            if let name = nodeName(id), let menu = makeContextMenu(for: id, name: name) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
                onGraphAction?()
                return
            }
        }
        pointer(.press, .right, event)
    }

    final class MenuContext {
        let nodeName: String
        let target: String
        init(_ nodeName: String, _ target: String = "") {
            self.nodeName = nodeName; self.target = target
        }
    }

    func makeContextMenu(for id: NodeID, name: String) -> NSMenu? {
        let menu = NSMenu(title: name)
        if canSendToOutput(id) {
            let winItem = NSMenuItem(title: "Send to Output Window", action: #selector(ctxSendToOutput(_:)), keyEquivalent: "")
            winItem.representedObject = MenuContext(name, "window")
            menu.addItem(winItem)
            for disp in OutputNode.listDisplays() {
                let dItem = NSMenuItem(title: "Send to Display \(disp.choiceLabel)", action: #selector(ctxSendToOutput(_:)), keyEquivalent: "")
                dItem.representedObject = MenuContext(name, "\(disp.index)")
                menu.addItem(dItem)
            }
            if hasActiveOutput {
                let blk = NSMenuItem(title: isOutputBlackout ? "Clear Output Blackout" : "Blackout Output",
                                     action: #selector(ctxToggleBlackout(_:)), keyEquivalent: "")
                blk.representedObject = MenuContext(name)
                menu.addItem(blk)
            }
            menu.addItem(.separator())
            let recTitle = isRecording ? "Stop Recording Movie" : "Record '\(name)' (ProRes)…"
            let recItem = NSMenuItem(title: recTitle, action: #selector(ctxToggleRecord(_:)), keyEquivalent: "")
            recItem.representedObject = MenuContext(name)
            menu.addItem(recItem)
            menu.addItem(.separator())
            for mixRow in paneRows() where mixRow.kind == "mix" && mixRow.name != name {
                let mixItem = NSMenuItem(title: "Add to \(mixRow.name)", action: #selector(ctxSendToMix(_:)), keyEquivalent: "")
                mixItem.representedObject = MenuContext(name, mixRow.name)
                menu.addItem(mixItem)
            }
            let newMixItem = NSMenuItem(title: "New Mix with '\(name)'", action: #selector(ctxSendToMix(_:)), keyEquivalent: "")
            newMixItem.representedObject = MenuContext(name, "")
            menu.addItem(newMixItem)
            for surfRow in paneRows() where surfRow.kind == "surface" && surfRow.name != name {
                let surfItem = NSMenuItem(title: "Route into \(surfRow.name)", action: #selector(ctxSendToSurface(_:)), keyEquivalent: "")
                surfItem.representedObject = MenuContext(name, surfRow.name)
                menu.addItem(surfItem)
            }
            let newSurfItem = NSMenuItem(title: "New Surface Warp with '\(name)'", action: #selector(ctxSendToSurface(_:)), keyEquivalent: "")
            newSurfItem.representedObject = MenuContext(name, "")
            menu.addItem(newSurfItem)
        }
        if panes[id] is ShaderNode {
            let editItem = NSMenuItem(title: "Edit Code", action: #selector(ctxEditCode(_:)), keyEquivalent: "")
            editItem.representedObject = MenuContext(name)
            let forkItem = NSMenuItem(title: "Fork Shader", action: #selector(ctxForkShader(_:)), keyEquivalent: "")
            forkItem.representedObject = MenuContext(name)
            menu.addItem(.separator())
            menu.addItem(editItem)
            menu.addItem(forkItem)
        } else if panes[id] is ImageNode || panes[id] is VideoNode || panes[id] is DocumentNode {
            let kindLabel = panes[id] is ImageNode ? "Image" : (panes[id] is VideoNode ? "Video" : "Document")
            let forkItem = NSMenuItem(title: "Fork \(kindLabel)", action: #selector(ctxForkShader(_:)), keyEquivalent: "")
            forkItem.representedObject = MenuContext(name)
            menu.addItem(.separator())
            menu.addItem(forkItem)
        }
        menu.addItem(.separator())
        let soloItem = NSMenuItem(title: soloed?.id == id ? "Restore Soloed Panes" : "Solo Pane", action: #selector(ctxSoloPane(_:)), keyEquivalent: "")
        soloItem.representedObject = MenuContext(name)
        let minItem = NSMenuItem(title: "Minimize Pane", action: #selector(ctxMinimizePane(_:)), keyEquivalent: "")
        minItem.representedObject = MenuContext(name)
        let closeItem = NSMenuItem(title: "Close Pane", action: #selector(ctxClosePane(_:)), keyEquivalent: "")
        closeItem.representedObject = MenuContext(name)
        menu.addItem(soloItem)
        menu.addItem(minItem)
        menu.addItem(closeItem)
        return menu
    }

    @objc private func ctxSendToOutput(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        _ = try? sendToOutput(named: ctx.nodeName, displayTarget: ctx.target)
    }

    @objc private func ctxSendToMix(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        if ctx.target.isEmpty {
            if let mixName = try? openMix(layers: 4) {
                _ = try? connect(ctx.nodeName, to: mixName, input: "layer1")
                selectPane(named: mixName)
            }
        } else {
            guard let mixID = try? node(named: ctx.target), let mix = panes[mixID] as? MixNode else { return }
            let wiredPorts = Set(graph.snapshot.wires.filter { $0.to == mixID }.map(\.toPort))
            let targetPort = (1...mix.layerCount).map { "layer\($0)" }.first { !wiredPorts.contains($0) } ?? "layer1"
            _ = try? connect(ctx.nodeName, to: ctx.target, input: targetPort)
            selectPane(named: ctx.target)
        }
    }

    @objc private func ctxToggleBlackout(_ sender: NSMenuItem) {
        toggleOutputBlackout()
    }

    @objc private func ctxToggleRecord(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        if isRecording {
            _ = try? stopRecording()
        } else {
            _ = try? startRecording(nodeName: ctx.nodeName)
        }
    }

    @objc private func ctxEditCode(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext,
              let id = try? node(named: ctx.nodeName),
              let shader = panes[id] as? ShaderNode else { return }
        _ = try? openCode(path: shader.url.path)
    }

    @objc private func ctxForkShader(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        _ = try? forkShader(ctx.nodeName, out: nil)
    }

    @objc private func ctxSendToSurface(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        if ctx.target.isEmpty {
            if let surfaceName = try? openSurface() {
                _ = try? connect(ctx.nodeName, to: surfaceName, input: "in")
                selectPane(named: surfaceName)
            }
        } else {
            _ = try? connect(ctx.nodeName, to: ctx.target, input: "in")
            selectPane(named: ctx.target)
        }
    }

    @objc private func ctxSoloPane(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext, let id = try? node(named: ctx.nodeName) else { return }
        try? toggleSolo(id)
    }

    @objc private func ctxMinimizePane(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext, let id = try? node(named: ctx.nodeName) else { return }
        try? setMinimized(id, true)
    }

    @objc private func ctxClosePane(_ sender: NSMenuItem) {
        guard let ctx = sender.representedObject as? MenuContext else { return }
        try? remove(named: ctx.nodeName)
    }
    override func rightMouseDragged(with event: NSEvent) { pointer(.motion, .right, event) }
    override func rightMouseUp(with event: NSEvent) { pointer(.release, .right, event) }
    override func otherMouseDown(with event: NSEvent) { pointer(.press, .middle, event) }
    override func otherMouseDragged(with event: NSEvent) { pointer(.motion, .middle, event) }
    override func otherMouseUp(with event: NSEvent) { pointer(.release, .middle, event) }

    override func scrollWheel(with event: NSEvent) {
        let pixel = canvasPixel(convert(event.locationInWindow, from: nil))
        // A document scrolls smoothly by the trackpad's own distance; a wheel click is 40 points.
        if let id = paneFrames().first(where: { $0.value.contains(pixel) })?.key, let document = panes[id] as? DocumentNode {
            document.scroll(by: -(event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 40))
            return
        }
        if let id = paneFrames().first(where: { $0.value.contains(pixel) })?.key, let model = panes[id] as? Model3DNode {
            if event.modifierFlags.contains(.shift) {
                let scale = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
                model.panBy(deltaX: Double(event.scrollingDeltaX) * scale, deltaY: -Double(event.scrollingDeltaY) * scale)
            } else {
                let rawY = Double(event.scrollingDeltaY)
                if abs(rawY) > 0.0001 {
                    let delta = event.hasPreciseScrollingDeltas ? rawY * 0.008 : rawY * 0.06
                    model.zoomBy(delta: -delta)
                    if let dist = model.paramValue("distance") { try? graph.setParam(id, "distance", dist) }
                }
            }
            needsPresent = true
            return
        }
        guard let (id, _) = hit(pixel), let session = terminal(id)?.session, let atlas, let window else { return }
        let lineHeight = CGFloat(atlas.cellHeight) / window.backingScaleFactor
        // Trackpads report points; mouse wheels report lines.
        scrollRemainder += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / lineHeight : event.scrollingDeltaY * 3
        let lines = Int(scrollRemainder)  // positive = wheel up = towards older lines
        scrollRemainder -= CGFloat(lines)
        guard lines != 0 else { return }
        let steps = min(abs(lines), 20)
        if session.wantsMouse && !event.modifierFlags.contains(.shift) {
            // The program handles scrolling itself: one wheel report per line.
            guard let input = mouseInput(.press, lines > 0 ? .wheelUp : .wheelDown, pixel, in: id) else { return }
            for _ in 0..<steps { session.mouse(input) }
        } else if session.isAlternateScreen {
            // Full-screen programs without mouse support (less, man) have no scrollback of
            // their own to show; the wheel becomes arrow keys, as other terminals do.
            for _ in 0..<steps { session.key(KeyInput(lines > 0 ? .up : .down)) }
        } else {
            session.scroll(lines: -lines)
        }
    }

    override func magnify(with event: NSEvent) {
        let pixel = canvasPixel(convert(event.locationInWindow, from: nil))
        if let id = paneFrames().first(where: { $0.value.contains(pixel) })?.key,
           let model = panes[id] as? Model3DNode {
            model.zoomBy(delta: -Double(event.magnification))
            if let dist = model.paramValue("distance") { try? graph.setParam(id, "distance", dist) }
            needsPresent = true
            return
        }
        super.magnify(with: event)
    }

    /// Debug: click the first name tag; returns what Cmd+C would then copy. Never touches
    /// the clipboard.
    func debugPressFirstTag() -> String? {
        guard let (id, frame) = tileFrames().first(where: { labels[$0.key] != nil }), let label = labels[id] else { return nil }
        let rect = nameTagRect(label.normal, in: frame)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        pointer(.press, .left, atPixel: center)
        pointer(.release, .left, atPixel: center)
        return textToCopy()
    }

    func debugFocusedKind() -> String { focused.flatMap { graph.snapshot.nodes[$0]?.kind } ?? "none" }
    func debugKinds() -> [String] { (paneLayout?.panes ?? []).compactMap { graph.snapshot.nodes[$0]?.kind } }
    func debugClickFirstPreview() {
        let frames = bodyFrames()  // in pane order, so the first preview opened is the one clicked
        guard let id = paneLayout?.panes.first(where: { terminal($0) == nil }), let frame = frames[id] else { return }
        let center = CGPoint(x: frame.midX, y: frame.midY + 40)  // below the name tag
        pointer(.press, .left, atPixel: center)
        pointer(.release, .left, atPixel: center)
    }

    /// Debug: scroll the first document pane as the trackpad would (positive = down).
    func debugScrollFirstDocument(by points: CGFloat) {
        (paneLayout?.panes.lazy.compactMap { self.panes[$0] as? DocumentNode }.first)?.scroll(by: points)
    }

    /// Debug: press on the first divider, drag it to a fraction of the canvas width, release;
    /// returns the first pane's width as a fraction of the canvas.
    func debugDragFirstDivider(toFraction f: CGFloat) -> String {
        let size = canvasPixels
        guard let d = paneLayout?.dividers(in: CGRect(origin: .zero, size: size), evenSplits: !config.resizableSplits).first,
              let first = paneLayout?.panes.first else { return "no divider" }
        let on = d.sideBySide ? CGPoint(x: d.position, y: d.area.midY) : CGPoint(x: d.area.midX, y: d.position)
        let to = CGPoint(x: size.width * f, y: on.y)
        pointer(.press, .left, atPixel: on)
        pointer(.motion, .left, atPixel: to)
        pointer(.release, .left, atPixel: to)
        return String(format: "first pane is %.2f of the width", (paneFrames()[first]?.width ?? 0) / size.width)
    }

    /// Debug: the canvas pixel at the middle of a cell of the focused pane.
    func debugPixel(cellX: Int, cellY: Int) -> CGPoint? {
        guard let atlas, let frame = focused.flatMap({ bodyFrames()[$0] }) else { return nil }
        return CGPoint(x: frame.minX + (CGFloat(cellX) + 0.5) * CGFloat(atlas.cellWidth),
                       y: frame.minY + (CGFloat(cellY) + 0.5) * CGFloat(atlas.cellHeight))
    }
}

// Input methods talk to the view through this protocol.
extension CanvasView: @preconcurrency NSTextInputClient {
    func plain(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        markedText = ""
        if handlingKey {
            committed += plain(string)                 // keyDown decides how to send it
        } else {
            focusedSession?.send(text: plain(string))  // emoji picker, dictation, services
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = plain(string)
    }

    func unmarkText() { markedText = "" }
    func hasMarkedText() -> Bool { !markedText.isEmpty }
    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: markedText.utf16.count)
    }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    /// Keys that are not text (arrows, Ctrl combinations...). Doing nothing here stops the
    /// system beep; keyDown then encodes the key itself.
    override func doCommand(by selector: Selector) {}

    /// Where the candidate window should appear: the focused pane's cursor cell, on screen.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window, let atlas, let id = focused, let frame = bodyFrames()[id],
              let cursor = terminal(id)?.session.grid().cursor else { return .zero }
        let scale = window.backingScaleFactor
        let cell = CGSize(width: CGFloat(atlas.cellWidth) / scale, height: CGFloat(atlas.cellHeight) / scale)
        // Pane frames count pixels from the top-left; the view counts points from the bottom-left.
        let top = bounds.height - frame.minY / scale - CGFloat(cursor.y) * cell.height
        let inView = NSRect(x: frame.minX / scale + CGFloat(cursor.x) * cell.width, y: top - cell.height,
                            width: cell.width, height: cell.height)
        return window.convertToScreen(convert(inView, to: nil))
    }
}

extension CanvasView: @preconcurrency CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        draw(to: update.drawable)
    }
}

@MainActor
func textureThumbnailImage(_ texture: MTLTexture, maxWidth: CGFloat = 160) -> NSImage? {
    guard texture.storageMode != .private else { return nil }
    let w = texture.width, h = texture.height
    guard w > 0, h > 0 else { return nil }
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    let sw = max(1, min(w, Int(maxWidth)))
    let sh = max(1, Int((CGFloat(h) * CGFloat(sw) / CGFloat(w)).rounded()))
    var out = [UInt8](repeating: 0, count: sw * sh * 4)

    if texture.pixelFormat == .bgra8Unorm {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        guard let image = bytes.withUnsafeMutableBytes({ buffer in
            CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)?.makeImage()
        }) else { return nil }
        let size = NSSize(width: sw, height: sh)
        let small = NSImage(size: size)
        small.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: image, size: .zero).draw(in: NSRect(origin: .zero, size: size))
        small.unlockFocus()
        return small
    }

    if texture.pixelFormat == .rgba16Float {
        var floats = [Float16](repeating: 0, count: w * h * 4)
        texture.getBytes(&floats, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        for y in 0..<sh {
            let sy = min(h - 1, y * h / sh)
            for x in 0..<sw {
                let sx = min(w - 1, x * w / sw)
                let src = (sy * w + sx) * 4
                let dst = (y * sw + x) * 4
                out[dst] = UInt8(clamping: Int((min(max(Float(floats[src + 2]), 0), 1) * 255).rounded()))
                out[dst + 1] = UInt8(clamping: Int((min(max(Float(floats[src + 1]), 0), 1) * 255).rounded()))
                out[dst + 2] = UInt8(clamping: Int((min(max(Float(floats[src]), 0), 1) * 255).rounded()))
                out[dst + 3] = 255
            }
        }
        guard let image = out.withUnsafeMutableBytes({ buffer in
            CGContext(data: buffer.baseAddress, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)?.makeImage()
        }) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: sw, height: sh))
    }

    return nil
}

@MainActor
final class KramaWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class FloatingBoardWindowDelegate: NSObject, NSWindowDelegate {
    let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose()
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var view: CanvasView?
    var content: ContentView?
    var settings: (window: NSPanel, model: SettingsModel)?
    var appearanceObservation: NSKeyValueObservation?
    var inspectorModel: InspectorModel?
    private var inspectorTimer: Timer?
    var showDeckModel: ShowDeckModel?
    private var deckTimer: Timer?
    let patchbayModel = PatchbayModel()
    let moodboardModel = MoodboardModel()
    let stage3DModel = Stage3DModel()
    let vaultModel = VaultModel()
    var vaultStore = VaultStore()
    var vaultIndexGeneration: UInt64 = 0
    var patchbayTimer: Timer?
    var stage3DTimer: Timer?
    var stage3DHost: Stage3DContainerView?
    var stage3DCamera = Stage3DCamera()
    var stage3DRenderer: Stage3DRenderer?
    var stage3DLastFrameTime: CFTimeInterval = CACurrentMediaTime()
    var stage3DLastHUDTick: CFTimeInterval = 0
    var stage3DNeedsRender = true
    var stage3DLastLightEnvRevision: UInt64 = 0
    var lensKeyMonitor: Any?
    var lastPrimaryLens: KramaLens = .workbench
    var floatingBoardWindow: KramaWindow?
    var floatingBoardHost: FloatingBoardContainerView?
    var floatingBoardDelegate: FloatingBoardWindowDelegate?
    var isFloatingBoardOpen: Bool { floatingBoardWindow?.isVisible == true }
    /// The status bar along the bottom of the window, refreshed twice a second.
    private var statusModel: StatusModel?
    private var statusTimer: Timer?
    /// The studio layout's toolbar and panes list.
    private var studioModel: StudioModel?
    private var tapTempo = TapTempo()

    /// Read the selected pane's settings into the inspector.
    func refreshInspector() {
        guard let model = inspectorModel, let content else { return }
        guard !content.inspector.isHidden else { return }
        if let state = view?.inspectorState() {
            model.name = state.name; model.kind = state.kind; model.specs = state.specs; model.values = state.values
            model.ensureLocalGroupsOpen()
            model.canFork = view?.focusedForkableFile != nil
            model.canEditCode = view?.focusedEditableFile != nil
            model.editLabel = (view?.focusedShaderFile != nil) ? "Code" : "Edit"
            if let v = view, let fid = v.focused {
                model.canSendToOutput = v.canSendToOutput(fid)
                model.isOnOutput = v.outputSourceIDs().contains(fid)
            } else {
                model.canSendToOutput = false
                model.isOnOutput = false
            }
            model.inputs = state.inputs.map { InspectorModel.Input(name: $0.input, source: $0.source) }; model.sources = state.sources
            model.passes = view?.inspectorPasses() ?? []
            if let drives = view?.inspectorDrives() {
                model.drives = drives.drives; model.driveSources = drives.sources; model.oscSends = drives.sends; model.bpm = view?.bpm ?? 120
                model.macros = view?.macros ?? [:]
                model.learning = view?.learningSetting
            }
            model.history = view?.history.entries(for: state.name).map {
                InspectorModel.Snapshot(number: $0.number, time: HistoryFormat.time($0.date), reason: $0.name ?? $0.reason, name: $0.name,
                                        picture: view?.snapshotPictures[$0.number])
            } ?? []
            model.pinnedParams = Set(view?.controlSurface.pinnedControls(for: state.name).map(\.paramName) ?? [])
            if let fid = view?.focused {
                model.exposedParams = Set(view?.patchbayState.exposedParams[fid] ?? [])
            } else {
                model.exposedParams = []
            }
            if let tl = view?.timeline {
                var tracked: Set<String> = []
                var atPlayhead: Set<String> = []
                for tr in tl.tracks {
                    if let (nodeName, paramName) = Bus.nodeParts(tr.address), nodeName == state.name {
                        if !tr.keyframes.isEmpty { tracked.insert(paramName) }
                        if tr.keyframes.contains(where: { abs($0.time - tl.playhead) <= 0.05 }) {
                            atPlayhead.insert(paramName)
                        }
                    }
                }
                model.keyframedParams = tracked
                model.keyframedAtPlayhead = atPlayhead
                var pending: Set<String> = []
                for addr in view?.timelineManualOverrides ?? [] {
                    if let (nodeName, paramName) = Bus.nodeParts(addr), nodeName == state.name {
                        pending.insert(paramName)
                    }
                }
                model.keyframedPending = pending
            } else {
                model.keyframedParams = []
                model.keyframedAtPlayhead = []
                model.keyframedPending = []
            }
            model.presentationMode = view?.controlSurface.isPresentationMode(node: state.name) ?? false
            model.sparklines = view?.inspectorSparklines(for: state.name) ?? [:]
        } else {
            model.name = ""; model.specs = []; model.values = [:]; model.inputs = []; model.passes = []; model.macros = [:]
            model.pinnedParams = []; model.exposedParams = []; model.keyframedParams = []; model.keyframedAtPlayhead = []; model.keyframedPending = []; model.presentationMode = false; model.sparklines = [:]
        }
    }

    /// View > Inspector: show or hide it. While shown it rereads values twice a second, so
    /// a playing position or a `krm edit` from the terminal shows up.
    @objc func toggleInspector(_ sender: Any?) {
        guard let content else { return }
        content.inspector.isHidden.toggle()
        inspectorVisibilityChanged()
    }

    /// Start or stop reading values into the inspector as it shows or hides.
    private func inspectorVisibilityChanged() {
        guard let content else { return }
        content.needsLayout = true
        inspectorTimer?.invalidate()
        inspectorTimer = nil
        if !content.inspector.isHidden {
            refreshInspector()
            // 20 times a second while a patch moves settings (every 0.5 s showed a 1 Hz LFO as
            // two values flipping); otherwise every 0.5 s.
            var tick = 0
            inspectorTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    tick += 1
                    if tick % 10 == 0 || self?.view?.patches.patches.isEmpty == false || self?.view?.learner != nil || self?.view?.timeline.isPlaying == true { self?.refreshInspector() }
                }
            }
        }
    }

    /// Window title bars, the search panel and the settings window follow the theme: dark
    /// or light controls by its background, and its colours where Krama draws them.
    func styleChrome(_ config: KramaConfig) {
        let dark = macOSIsDark()
        let ui = UIColors(config, darkMode: dark)
        let appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
        // The whole app, including the menus that drop down from the menu bar and the
        // system colour and file panels. With the System theme it follows macOS instead, so
        // the System theme can still see when macOS changes mode.
        NSApp.appearance = config.theme == .system ? nil : appearance
        window?.appearance = appearance
        floatingBoardWindow?.appearance = appearance
        settings?.window.appearance = appearance
        content?.left.applyTheme(config, darkMode: dark)
        content?.panel.applyTheme(config, darkMode: dark)
        content?.palette.applyTheme(config, darkMode: dark)
        content?.resizable = config.resizableSplits
        if let model = inspectorModel {
            model.ui = ui
        }
        showDeckModel?.ui = ui
        patchbayModel.ui = ui
        moodboardModel.ui = ui
        stage3DModel.ui = ui
        moodboardModel.isPoppedOut = isFloatingBoardOpen
        moodboardModel.alwaysOnTop = config.boardAlwaysOnTop
        moodboardModel.borderless = config.boardBorderless
        vaultModel.ui = ui
        studioModel?.ui = ui
        if let model = statusModel {
            model.ui = ui
        }
    }

    func applyWindowChrome(_ config: KramaConfig) {
        if let window {
            window.level = config.windowAlwaysOnTop ? .floating : .normal
            window.isMovableByWindowBackground = false
            let borderless = config.windowBorderless
            // Never mutate window.styleMask at runtime: tearing down NSThemeFrame on macOS leaves
            // live NSHostingView HoverEventDispatchers with dangling NSViewResponder pointers.
            window.titleVisibility = borderless ? .hidden : .visible
            window.titlebarAppearsTransparent = borderless
            window.titlebarSeparatorStyle = borderless ? .none : .automatic
            if !borderless { window.title = "krama" }
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(btn)?.isHidden = borderless
            }
            content?.borderlessChrome = borderless
            content?.needsLayout = true
            content?.layoutSubtreeIfNeeded()
            if let content, window.firstResponder == nil || window.firstResponder === window {
                let target: NSResponder? = content.showsStage
                    ? (self.stage3DHost?.viewport ?? content.stage)
                    : (content.showsBoard
                        ? content.board
                        : (content.showsPatchbay ? content.patchbay : self.view))
                if let target { window.makeFirstResponder(target) }
            }
        }
        applyFloatingBoardChrome(config)
    }

    func applyFloatingBoardChrome(_ config: KramaConfig) {
        guard let boardWin = floatingBoardWindow else { return }
        boardWin.level = config.boardAlwaysOnTop ? .floating : .normal
        boardWin.isMovableByWindowBackground = false
        let borderless = config.boardBorderless
        boardWin.titleVisibility = borderless ? .hidden : .visible
        boardWin.titlebarAppearsTransparent = borderless
        boardWin.titlebarSeparatorStyle = borderless ? .none : .automatic
        if !borderless { boardWin.title = "krama Moodboard" }
        for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            boardWin.standardWindowButton(btn)?.isHidden = borderless
        }
        floatingBoardHost?.borderlessChrome = borderless
        floatingBoardHost?.needsLayout = true
        floatingBoardHost?.layoutSubtreeIfNeeded()
    }

    func setFloatingBoardOpen(_ open: Bool) {
        guard let view else { return }
        if open {
            let boardWin: KramaWindow
            if let existing = floatingBoardWindow {
                boardWin = existing
            } else {
                let mainFrame = window?.frame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
                let w: CGFloat = 520, h: CGFloat = 460
                let origin = NSPoint(x: max(20, mainFrame.maxX - w - 24), y: max(40, mainFrame.maxY - h - 64))
                let created = KramaWindow(
                    contentRect: NSRect(origin: origin, size: NSSize(width: w, height: h)),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                created.minSize = NSSize(width: 300, height: 240)
                created.isReleasedWhenClosed = false
                let host = FloatingBoardContainerView(model: moodboardModel)
                created.contentView = host
                let delegate = FloatingBoardWindowDelegate { [weak self] in
                    self?.setFloatingBoardOpen(false)
                }
                created.delegate = delegate
                floatingBoardWindow = created
                floatingBoardHost = host
                floatingBoardDelegate = delegate
                boardWin = created
            }
            let dark = macOSIsDark()
            let ui = UIColors(view.config, darkMode: dark)
            boardWin.appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
            moodboardModel.isPoppedOut = true
            applyFloatingBoardChrome(view.config)
            if view.patchbayState.activeLens == .board {
                switchLens(lastPrimaryLens == .board ? .workbench : lastPrimaryLens)
            }
            boardWin.makeKeyAndOrderFront(nil)
            if let hostView = floatingBoardHost?.host {
                boardWin.makeFirstResponder(hostView)
            }
        } else {
            moodboardModel.isPoppedOut = false
            floatingBoardWindow?.orderOut(nil)
        }
        refreshBoard()
        refreshStudio()
        refreshInspector()
    }

    func toggleFloatingBoard() {
        setFloatingBoardOpen(!isFloatingBoardOpen)
    }

    func bringFloatingBoardToFront() {
        guard isFloatingBoardOpen, let boardWin = floatingBoardWindow else {
            setFloatingBoardOpen(true)
            return
        }
        boardWin.makeKeyAndOrderFront(nil)
        if let hostView = floatingBoardHost?.host {
            boardWin.makeFirstResponder(hostView)
        }
    }

    private func appearanceChanged() {
        guard let view, view.config.theme == .system else { return }
        let resolved = view.config.withTheme(.system, darkMode: macOSIsDark())
        if let model = settings?.model { model.config = resolved } else { view.apply(resolved); styleChrome(resolved) }  // the model also saves
    }
    let debugRun: (seconds: Double, output: URL)?
    let showManifestURL: URL?
    var debugScripted = true
    let registry = CommandRegistry()
    let mcpHost = MCPHostManager()
    let bridgeStore = AppBridgeStore()
    var activeBridgeNamespaces: Set<String> = []
    var server: SocketServer?
    private var showModeActivity: NSObjectProtocol?
    private var preShowConfig: KramaConfig?
    private var aboutWindow: NSWindow?
    private var updateWindow: NSPanel?
    private let updateState = KramaUpdateState()
    private var updateTimer: Timer?
    private var kioskWatchdog: KioskWatchdog?
    private var kioskTimer: Timer?
    private var kioskExpectedOutput = false
    private var kioskDisplayIndex: Int?
    var configLoadWarning: String?

    init(debugRun: (Double, URL)?, showManifestURL: URL? = nil) {
        self.debugRun = debugRun
        self.showManifestURL = showManifestURL
    }

    private func applyAppIcon() {
        if let img = KramaBrandAssets.appIcon {
            NSApp.applicationIconImage = img
        }
    }

    @objc func showAbout(_ sender: Any?) {
        let ui = studioModel?.ui ?? UIColors(view?.config ?? KramaConfig(), darkMode: macOSIsDark())
        if let existing = aboutWindow {
            existing.contentViewController = NSHostingController(rootView: KramaAboutView(ui: ui))
            existing.appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
            existing.makeKeyAndOrderFront(sender)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = makeAboutWindow(ui: ui)
        aboutWindow = win
        win.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func checkForUpdates(_ sender: Any?) {
        performUpdateCheck(manual: true)
    }

    private func scheduleAutomaticUpdateChecks() {
        updateTimer?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.view?.config.autoCheckUpdates == true else { return }
            self.performUpdateCheck(manual: false)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60 * 24, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.view?.config.autoCheckUpdates == true else { return }
                self.performUpdateCheck(manual: false)
            }
        }
    }

    private func showUpdateReminderWindow() {
        let ui = studioModel?.ui ?? UIColors(view?.config ?? KramaConfig(), darkMode: macOSIsDark())
        updateState.onInstall = { [weak self] release in
            self?.installUpdate(release)
        }
        updateState.onRemindLater = { [weak self] in
            self?.updateWindow?.orderOut(nil)
        }
        updateState.onSkipVersion = { [weak self] release in
            guard let self, var cfg = self.view?.config else { return }
            cfg.skippedUpdateVersion = release.version.description
            self.applyNewConfig(cfg, saveToFile: true)
            self.updateWindow?.orderOut(nil)
        }
        updateState.onOpenReleasePage = { url in
            NSWorkspace.shared.open(url)
        }

        if let existing = updateWindow {
            existing.contentViewController = NSHostingController(rootView: KramaUpdateReminderView(state: updateState, ui: ui))
            existing.appearance = NSAppearance(named: ui.dark ? .darkAqua : .aqua)
            existing.orderFront(nil)
            return
        }
        let panel = makeUpdateWindow(state: updateState, ui: ui)
        updateWindow = panel
        panel.orderFront(nil)
    }

    private func syncUpdateSettingsStatus() {
        settings?.model.isCheckingUpdates = updateState.isChecking
        settings?.model.updateStatus = updateState.statusMessage
    }

    func performUpdateCheck(manual: Bool) {
        guard let config = view?.config else { return }
        guard !updateState.isChecking && !updateState.isInstalling else { return }
        let configuredRepo = config.updateRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = configuredRepo.isEmpty ? KramaUpdateChecker.defaultRepo : configuredRepo

        updateState.isChecking = true
        updateState.errorMessage = nil
        updateState.installCompleteMessage = nil
        updateState.statusMessage = "Checking…"
        syncUpdateSettingsStatus()

        let currentVer = KramaBrandAssets.versionString
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.updateState.isChecking = false
                self.syncUpdateSettingsStatus()
            }
            do {
                let result = try await KramaUpdateChecker.checkLatestRelease(repo: repo, currentVersionString: currentVer)
                switch result {
                case .notConfigured:
                    self.updateState.statusMessage = "Set GitHub repo to check"
                case .upToDate(let current, _):
                    self.updateState.availableRelease = nil
                    self.updateState.statusMessage = "Up to date (v\(current.description))"
                    if manual, self.settings?.window.isVisible != true {
                        let alert = NSAlert()
                        alert.alertStyle = .informational
                        alert.messageText = "Krama is Up to Date"
                        alert.informativeText = "Krama v\(current.description) is currently the newest release available."
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    }
                case .updateAvailable(_, let release):
                    self.updateState.availableRelease = release
                    self.updateState.statusMessage = "Update available: v\(release.version.description)"
                    let latestCfg = self.view?.config ?? config
                    if !manual && latestCfg.skippedUpdateVersion == release.version.description {
                        return
                    }
                    if latestCfg.autoInstallUpdates && release.dmgDownloadURL != nil {
                        self.showUpdateReminderWindow()
                        self.installUpdate(release)
                    } else {
                        self.showUpdateReminderWindow()
                    }
                }
            } catch {
                self.updateState.statusMessage = "Check failed"
                self.updateState.errorMessage = error.localizedDescription
                if manual {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Could Not Check for Updates"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    private func installUpdate(_ release: KramaReleaseInfo) {
        guard !updateState.isInstalling else { return }
        guard release.dmgDownloadURL != nil else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        updateState.isInstalling = true
        updateState.errorMessage = nil
        updateState.installCompleteMessage = nil
        updateState.installProgress = 0.02
        updateState.installPhase = "Starting download…"
        updateState.statusMessage = "Installing v\(release.version.description)…"
        syncUpdateSettingsStatus()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await KramaUpdateInstaller.install(release: release) { [weak self] phase, progress in
                    Task { @MainActor in
                        self?.updateState.installPhase = phase
                        self?.updateState.installProgress = progress
                    }
                }
                self.updateState.isInstalling = false
                switch outcome {
                case .willRelaunchFromAppBundle:
                    self.updateState.installCompleteMessage = "Update installed — relaunching Krama…"
                    self.updateState.statusMessage = "Relaunching…"
                    self.syncUpdateSettingsStatus()
                    NSApp.terminate(nil)
                case .openedMountedDMG:
                    self.updateState.installCompleteMessage = "Opened installer DMG in Finder — drag Krama.app into Applications."
                    self.updateState.statusMessage = "Installer DMG opened"
                    self.syncUpdateSettingsStatus()
                }
            } catch {
                self.updateState.isInstalling = false
                self.updateState.errorMessage = error.localizedDescription
                self.updateState.statusMessage = "Install failed"
                self.syncUpdateSettingsStatus()
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyAppIcon()
        do {
            let socketPath = defaultSocketPath()
            let loadedConfig = loadConfig()
            var config = loadedConfig.config
            configLoadWarning = loadedConfig.warning
            // The studio layout opens big enough for its panels: sized before the shell starts,
            // as resizing it afterwards makes zsh redraw its prompt with a stray %.
            let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let frame = config.studioLayout ? NSRect(x: 0, y: 0, width: area.width * 0.88, height: area.height * 0.88 - 28)
                                            : NSRect(x: 0, y: 0, width: 860, height: 540)
            if config.theme == .system { config = config.withTheme(.system, darkMode: macOSIsDark()) }
            let view = try CanvasView(frame: frame, context: try RenderContext(), config: config, socketPath: socketPath)
            // The System theme follows macOS light/dark mode while Krama runs.
            appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { self?.appearanceChanged() }
            }
            registerCommands(view)
            registry.allowExternal = config.agentsAllowExternal
            registry.mcpEnabled = config.mcpServerEnabled
            let registry = self.registry
            let server = SocketServer(path: socketPath, queue: .main) { request, reply in
                MainActor.assumeIsolated {
                    registry.handleAsync(request, completion: reply)
                }
            }
            server.eventKinds = Set(CanvasView.eventKinds)
            server.eventsEnabled = config.agentEvents  // off unless turned on in Settings
            view.onEvent = { [weak server] kind, fields in server?.broadcast(kind, fields) }  // both on the main queue
            do { try server.start(); self.server = server } catch {
                // The terminal still works without the socket; only `krm` commands do not.
                FileHandle.standardError.write(Data("Krama: \(error). The krm command will not work in this window.\n".utf8))
            }
            let window = KramaWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
            window.title = "krama"
            // Krama has one window for now, so macOS's automatic window tabs (View > Show Tab
            // Bar) would only show an empty bar; they are turned off.
            NSWindow.allowsAutomaticWindowTabbing = false
            // Search scope: the home folder, or $KRAMA_SEARCH_SCOPE (used by automated checks).
            let scope: [Any] = ProcessInfo.processInfo.environment["KRAMA_SEARCH_SCOPE"].map { [$0] } ?? [NSMetadataQueryUserHomeScope]
            let panel = SearchPanel(scopes: scope)
            panel.setShowsGrid(config.searchDefaultGrid)
            panel.onOpen = { [weak self] url in
                _ = try? view.preview(path: url.path)
                self?.refreshInspector()
                self?.refreshStudio()
            }
            panel.onClose = { [weak self] in self?.toggleSearch(nil) }
            let inspectorModel = InspectorModel()
            inspectorModel.onSet = { [weak self] name, value in
                view.setSelected(name, value)
                self?.refreshInspector()
                self?.refreshStudio()
            }
            inspectorModel.onResetParam = { [weak self] name in
                view.resetSelectedParam(name)
                self?.refreshInspector()
                self?.refreshStudio()
            }
            inspectorModel.onRename = { [weak self, weak inspectorModel] newName in
                guard let current = inspectorModel?.name else { return }
                do { try view.rename(current, to: newName); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onDrive = { [weak self, weak inspectorModel] setting, drive in
                do { try view.setDrive(setting, drive); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
                self?.refreshPatchbay()
            }
            inspectorModel.onMacro = { [weak self, weak inspectorModel] name, value in
                do { _ = try view.setMacro(name, value); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onEditCode = { [weak self, weak inspectorModel] in
                guard let file = view.focusedEditableFile else { return }
                do { _ = try view.openCode(path: file); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onSendToOutput = { [weak self, weak inspectorModel] in
                guard let name = inspectorModel?.name, !name.isEmpty else { return }
                if inspectorModel?.isOnOutput == true,
                   let outName = view.paneRows().first(where: { $0.kind == "output" })?.name {
                    view.selectPane(named: outName)
                } else {
                    do { _ = try view.sendToOutput(named: name); inspectorModel?.status = "" } catch {
                        inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                    }
                }
                self?.refreshInspector()
                self?.refreshStudio()
            }
            inspectorModel.onForkShader = { [weak self, weak inspectorModel] in
                do { _ = try view.forkShader("@sel", out: nil); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
                self?.refreshStudio()
            }
            inspectorModel.onLearn = { [weak self, weak inspectorModel] setting, start in
                guard let name = inspectorModel?.name else { return }
                do { _ = try view.learn(start ? Bus.nodeAddress(name, setting) : nil); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onOSCSend = { [weak self, weak inspectorModel] setting, path in
                do { try view.setOSCSend(setting, path); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onRestore = { [weak self, weak inspectorModel] number in
                do { _ = try view.restore(number); inspectorModel?.status = "" } catch {
                    inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshInspector()
            }
            inspectorModel.onDeleteSnapshot = { [weak self] number in
                try? view.deleteSnapshot(number)
                self?.refreshInspector()
            }
            inspectorModel.onRenameSnapshot = { [weak self] number, name in
                view.history.rename(number, to: name)
                self?.refreshInspector()
            }
            inspectorModel.onSaveSnapshot = { [weak self, weak inspectorModel] name in
                if let id = view.focused {
                    let snapshotName = name.isEmpty ? "Snapshot \(view.history.entries.count + 1)" : name
                    if view.takeSnapshot(id, reason: "saved", name: snapshotName) == nil {
                        inspectorModel?.status = "No changes since last snapshot"
                    } else {
                        inspectorModel?.status = ""
                    }
                }
                self?.refreshInspector()
            }
            inspectorModel.onTempo = { [weak self] bpm in
                view.bpm = min(max(bpm, 20), 300)
                self?.refreshInspector()
            }
            inspectorModel.onRandomizeOrReset = { [weak self] local, group, reset in
                view.randomizeOrReset(local: local, reset: reset, group: group)
                self?.refreshInspector()
                self?.refreshStudio()
            }
            inspectorModel.onConnect = { [weak self, weak inspectorModel] input, source in
                guard let current = inspectorModel?.name else { return }
                do {
                    if let source { _ = try view.connect(source, to: current, input: input) } else { try view.disconnect(current, input: input) }
                    inspectorModel?.status = ""
                } catch { inspectorModel?.status = (error as? CommandError)?.message ?? "\(error)" }
                self?.refreshInspector()
                self?.refreshPatchbay()
            }
            inspectorModel.onTogglePin = { [weak self, weak inspectorModel] param in
                guard let name = inspectorModel?.name, !name.isEmpty else { return }
                _ = view.controlSurface.togglePin(node: name, param: param)
                self?.refreshInspector()
                self?.refreshDeck()
            }
            inspectorModel.onToggleExpose = { [weak self] param in
                guard let fid = view.focused else { return }
                _ = view.patchbayState.toggleExposedParam(param, on: fid)
                self?.refreshInspector()
                self?.refreshPatchbay()
            }
            inspectorModel.onToggleKeyframe = { [weak self, weak inspectorModel] param in
                guard let name = inspectorModel?.name, !name.isEmpty else { return }
                view.toggleTimelineKeyframe(nodeName: name, paramName: param)
                self?.refreshInspector()
                self?.refreshDeck()
            }
            inspectorModel.onTogglePresentation = { [weak self, weak inspectorModel] in
                guard let name = inspectorModel?.name, !name.isEmpty else { return }
                _ = view.controlSurface.togglePresentationMode(node: name)
                self?.refreshInspector()
                self?.refreshDeck()
            }
            inspectorModel.onOpenControlSurface = { [weak self] in
                self?.openControlSurface()
            }
            self.inspectorModel = inspectorModel
            view.onSelectionChange = { [weak self] in self?.inspectorModel?.status = ""; self?.refreshInspector(); self?.refreshStudio() }
            view.onGraphAction = { [weak self] in
                self?.refreshInspector()
                self?.refreshStudio()
                if let sm = self?.statusModel { self?.view?.fillStatus(sm) }
            }
            view.onWorkspaceThemeLoaded = { [weak self, weak view] state in
                guard let self, let view else { return }
                var next = view.config
                if let fg = state.foreground { next.terminal.foreground = fg }
                if let bg = state.background { next.terminal.background = bg }
                if let sel = state.selection { next.terminal.selection = sel }
                if let ff = state.fontFamily, !ff.isEmpty { next.terminal.fontFamily = ff }
                if let fs = state.fontSize, (6...96).contains(fs) { next.terminal.fontSize = fs }
                if state.theme == .custom {
                    next.theme = .custom
                } else {
                    next = next.withTheme(state.theme, darkMode: macOSIsDark())
                }
                self.applyNewConfig(next, saveToFile: false)
            }
            view.onWorkspaceLensLoaded = { [weak self] lens in
                self?.switchLens(lens)
            }
            self.lastConfigMTime = self.configFileMTime()
            let statusModel = StatusModel()
            statusModel.onCancelLearn = { [weak self] in
                _ = try? view.learn(nil)
                if let model = self?.statusModel { view.fillStatus(model) }
                self?.refreshInspector()
            }
            self.statusModel = statusModel
            // Ten times a second for the level meter and beat pulse; the rest twice a second.
            var statusTick = 0
            statusTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let model = self.statusModel else { return }
                    statusTick += 1
                    if statusTick % 5 == 0 {
                        self.pollConfigLiveReload()
                        self.view?.fillStatus(model)
                        self.refreshStudio()
                        self.refreshSettingsStatus()
                    } else {
                        self.view?.fillLevel(model)
                        if let view = self.view {
                            self.studioModel?.beatPhase = view.masterClock.beatPhase
                            self.studioModel?.transportPlaying = view.masterClock.isPlaying
                            self.studioModel?.transportTime = view.masterClock.formattedTime
                            self.studioModel?.transportSpeed = view.masterClock.speed
                        }
                    }
                }
            }
            let studioModel = StudioModel()
            self.studioModel = studioModel
            studioModel.onAction = { [weak self] action in
                switch action {
                case .about: self?.showAbout(nil)
                case .lensWorkbench: self?.switchLens(.workbench)
                case .lensPatchbay: self?.switchLens(.patchbay)
                case .lensBoard: self?.switchLens(.board)
                case .lensStage3D: self?.switchLens(.stage3d)
                case .toggleFloatingBoard: self?.toggleFloatingBoard()
                case .splitRight: view.splitRight(nil)
                case .splitDown: view.splitDown(nil)
                case .arrangeBinaryTree: view.arrangeBinaryTree(nil)
                case .sidebar: self?.toggleSidebar(nil)
                case .inspector: self?.toggleInspector(nil)
                case .deck: self?.toggleShowDeck(nil)
                case .surface: self?.toggleControlSurface(nil)
                case .newMix: self?.newMixNode(nil)
                case .fullScreen: self?.window?.toggleFullScreen(nil)
                case .undo: view.undo(nil)
                case .redo: view.redo(nil)
                case .output:
                    if let fid = view.focused, view.canSendToOutput(fid), let name = view.nodeName(fid) {
                        if view.outputSourceIDs().contains(fid),
                           let existing = view.paneRows().first(where: { $0.kind == "output" }) {
                            view.selectPane(named: existing.name)
                        } else {
                            _ = try? view.sendToOutput(named: name)
                        }
                    } else if let existing = view.paneRows().first(where: { $0.kind == "output" }) {
                        view.selectPane(named: existing.name)
                    } else if let preview = view.paneRows().first(where: { $0.kind != "terminal" && $0.kind != "code" && $0.kind != "output" }) {
                        _ = try? view.sendToOutput(named: preview.name)
                    } else {
                        _ = try? view.openOutput()
                    }
                    self?.refreshInspector()
                case .blackout:
                    view.toggleOutputBlackout()
                    self?.refreshInspector()
                case .record:
                    if view.isRecording {
                        _ = try? view.stopRecording()
                    } else {
                        var recTarget: String? = nil
                        switch view.config.recordSource {
                        case "focused":
                            if let fid = view.focused, view.canSendToOutput(fid) {
                                recTarget = view.nodeName(fid)
                            }
                        case "program":
                            if let mixRow = view.paneRows().first(where: { $0.kind == "mix" || $0.kind == "surface" }) {
                                recTarget = mixRow.name
                            }
                        default:
                            recTarget = nil
                        }
                        _ = try? view.startRecording(nodeName: recTarget)
                    }
                    if let sm = self?.statusModel { view.fillStatus(sm) }
                case .showMode: self?.toggleShowMode(nil)
                case .settings: self?.showSettings(nil)
                }
                self?.refreshStudio()
            }
            studioModel.onSelect = { [weak self] name in view.selectPane(named: name); self?.refreshStudio() }
            studioModel.onSendToOutput = { [weak self] name in
                _ = try? view.sendToOutput(named: name)
                self?.refreshInspector()
                self?.refreshStudio()
            }
            studioModel.onMinimize = { [weak self] name in
                if let id = try? view.node(named: name) { try? view.setMinimized(id, !view.isMinimized(id)) }
                self?.refreshStudio()
            }
            studioModel.onSolo = { [weak self] name in
                if let id = try? view.node(named: name) { try? view.toggleSolo(id) }
                self?.refreshStudio()
            }
            studioModel.onClose = { [weak self] name in
                try? view.remove(named: name)
                self?.refreshStudio()
            }
            studioModel.onTempo = { [weak self] bpm in
                let clamped = min(max(bpm, 20), 300)
                view.bpm = clamped
                if view.externalClock.source == .abletonLink { view.externalClock.link.sendTempo(clamped) }
                self?.refreshStudio()
            }
            studioModel.onTap = { [weak self] in
                if let bpm = self?.tapTempo.tap(at: CACurrentMediaTime()) {
                    let rounded = bpm.rounded()
                    view.bpm = rounded
                    if view.externalClock.source == .abletonLink { view.externalClock.link.sendTempo(rounded) }
                }
                self?.refreshStudio()
            }
            studioModel.onTransportToggle = { [weak self] in
                view.toggleTransport()
                if view.externalClock.source == .abletonLink { view.externalClock.link.sendPlaying(view.masterClock.isPlaying) }
                self?.refreshStudio()
            }
            studioModel.onTransportReset = { [weak self] in
                view.resetMasterClock()
                self?.refreshStudio()
                self?.refreshInspector()
            }
            studioModel.onSetClockSource = { [weak self] src in
                view.setClockSource(src)
                self?.refreshStudio()
                self?.refreshDeck()
            }
            studioModel.onToggleClockLockTimeline = { [weak self] in
                view.externalClock.lockTimeline.toggle()
                self?.refreshStudio()
                self?.refreshDeck()
            }
            studioModel.onToggleMIDIClockOut = { [weak self] in
                view.externalClock.midiClockOut.toggle()
                self?.refreshStudio()
            }
            studioModel.onSetLTCNode = { [weak self] nodeName in
                view.externalClock.ltcNodeName = nodeName
                view.refreshLTCAudioTap()
                self?.refreshStudio()
            }
            let showDeckModel = ShowDeckModel()
            showDeckModel.ui = UIColors(config, darkMode: macOSIsDark())
            showDeckModel.onLaunchClip = { [weak self, weak showDeckModel] layer, col in
                do { try view.deckLaunch(layer: layer, column: col); showDeckModel?.status = "" } catch {
                    showDeckModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshDeck()
            }
            showDeckModel.onLaunchColumn = { [weak self, weak showDeckModel] col in
                do { try view.deckLaunchColumn(col); showDeckModel?.status = "" } catch {
                    showDeckModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshDeck()
            }
            showDeckModel.onClearLayer = { [weak self] layer in
                view.deckClearLayer(layer)
                self?.refreshDeck()
            }
            showDeckModel.onAddLayer = { [weak self] in
                view.showDeck.addLayer()
                self?.refreshDeck()
            }
            showDeckModel.onAddColumn = { [weak self] in
                view.showDeck.addColumn()
                self?.refreshDeck()
            }
            showDeckModel.onSetLayerBlend = { [weak self] layer, mode in
                guard view.showDeck.layers.indices.contains(layer) else { return }
                view.showDeck.layers[layer].blendMode = mode
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onSetLayerOpacity = { [weak self] layer, opacity in
                guard view.showDeck.layers.indices.contains(layer) else { return }
                view.showDeck.layers[layer].opacity = min(max(opacity, 0), 1)
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onToggleLayerBypass = { [weak self] layer in
                guard view.showDeck.layers.indices.contains(layer) else { return }
                view.showDeck.layers[layer].bypass.toggle()
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onToggleLayerSolo = { [weak self] layer in
                guard view.showDeck.layers.indices.contains(layer) else { return }
                view.showDeck.layers[layer].solo.toggle()
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onAssignFile = { [weak self, weak showDeckModel] layer, col in
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.title = "Choose Media or Shader for Deck L\(layer + 1) · C\(col + 1)"
                if panel.runModal() == .OK, let url = panel.url {
                    do {
                        try view.deckAssignFile(layer: layer, column: col, path: url.path)
                        showDeckModel?.status = ""
                    } catch {
                        showDeckModel?.status = (error as? CommandError)?.message ?? "\(error)"
                    }
                    self?.refreshDeck()
                }
            }
            showDeckModel.onAssignPane = { [weak self, weak showDeckModel] layer, col, name in
                do {
                    try view.deckAssignPane(layer: layer, column: col, nodeName: name)
                    showDeckModel?.status = ""
                } catch {
                    showDeckModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshDeck()
            }
            showDeckModel.onUpdateClip = { [weak self] layer, col, clip in
                view.deckUpdateClip(layer: layer, column: col, clip: clip)
                self?.refreshDeck()
            }
            showDeckModel.onToggleBlindPreview = { [weak self] on in
                view.showDeck.blindPreview = on
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onTakePreview = { [weak self] in
                view.deckTakePreview()
                self?.refreshDeck()
            }
            showDeckModel.onSetCrossfader = { [weak self] val in
                view.showDeck.crossfader = min(max(val, 0), 1)
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onSendProgramToOutput = { [weak self, weak showDeckModel] in
                do { try view.deckSendProgramToOutput(); showDeckModel?.status = "" } catch {
                    showDeckModel?.status = (error as? CommandError)?.message ?? "\(error)"
                }
                self?.refreshDeck()
                self?.refreshStudio()
            }
            showDeckModel.onCaptureCue = { [weak self] name, fade in
                _ = view.captureCue(name: name, fade: fade)
                self?.refreshDeck()
            }
            showDeckModel.onGoCue = { [weak self] index in
                view.cueGo(index: index)
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onNextCue = { [weak self] in
                _ = view.cueNext()
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onPrevCue = { [weak self] in
                _ = view.cuePrevious()
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onUpdateCue = { [weak self] index, updated in
                if let updated, view.cueStack.cues.indices.contains(index) {
                    view.cueStack.cues[index] = updated
                } else if view.cueStack.cues.indices.contains(index) {
                    if view.config.cueConfirmDelete {
                        let cue = view.cueStack.cues[index]
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "Delete Cue \(cue.number) (\(cue.name))?"
                        alert.addButton(withTitle: "Delete")
                        alert.addButton(withTitle: "Cancel")
                        guard alert.runModal() == .alertFirstButtonReturn else { return }
                    }
                    view.cueStack.removeCue(at: index)
                }
                self?.refreshDeck()
            }
            showDeckModel.onTimelineUpdate = { [weak self] updated in
                view.timeline = updated
                view.timelineManualOverrides.removeAll()
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.syncTimelineNodes()
                view.needsPresent = true
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelinePlayPause = { [weak self] play in
                if !play && view.timeline.isRecording {
                    view.setTimelineRecording(false)
                }
                view.timeline.isPlaying = play
                if play {
                    view.timelineManualOverrides.removeAll()
                    view.lastTimelineTick = CACurrentMediaTime()
                }
                view.syncTimelineNodes()
                view.needsPresent = true
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelineStop = { [weak self] in
                view.timeline.stop()
                view.timelineManualOverrides.removeAll()
                view.lastTimelineTick = nil
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.syncTimelineNodes()
                view.needsPresent = true
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelineSeek = { [weak self] sec in
                view.timeline.seek(to: sec)
                view.timelineManualOverrides.removeAll()
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.syncTimelineNodes()
                view.needsPresent = true
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelineReleaseWait = { [weak self] in
                if let fired = view.timeline.releaseWait() {
                    view.emit("timeline_trigger", ["name": .string(fired.name), "address": .string(fired.condition.address), "manual": .bool(true)])
                }
                view.syncTimelineNodes()
                view.needsPresent = true
                self?.refreshDeck()
            }
            showDeckModel.onTimelineAddTrack = { [weak self] address, name, lo, hi in
                var tr = view.timeline.addTrack(name: name, address: address, minValue: lo, maxValue: hi)
                let cur = view.readTimelineTargetValue(for: address) ?? (lo + (hi - lo) * 0.5)
                let endVal = min(max(lo + (hi - lo) * 0.85, lo), hi)
                tr.upsertKeyframe(TimelineKeyframe(time: 0, value: min(max(cur, lo), hi), interpolation: .bezier))
                tr.upsertKeyframe(TimelineKeyframe(time: min(4.0, view.timeline.duration * 0.5), value: endVal, interpolation: .bezier))
                if let idx = view.timeline.tracks.firstIndex(where: { $0.id == tr.id }) {
                    view.timeline.tracks[idx] = tr
                }
                view.syncTimelineNodes()
                self?.refreshDeck()
            }
            showDeckModel.onTimelineOpenNode = { [weak self] in
                _ = try? view.openTimelineNode()
                self?.refreshStudio()
                self?.refreshDeck()
            }
            showDeckModel.onTimelineReadCurrentValue = { address in
                view.readTimelineTargetValue(for: address)
            }
            showDeckModel.onTimelineToggleRecord = { [weak self] active in
                view.setTimelineRecording(active)
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelineUndoTake = { [weak self] in
                _ = view.undoTimelineRecordingTake()
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTimelineSimplifyTrack = { [weak self] trackID in
                view.simplifyTimelineTracks(trackID: trackID)
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onClockSourceChange = { [weak self] src in
                view.setClockSource(src)
                self?.refreshStudio()
                self?.refreshDeck()
            }
            showDeckModel.onClockToggleLock = { [weak self] in
                view.externalClock.lockTimeline.toggle()
                self?.refreshStudio()
                self?.refreshDeck()
            }
            showDeckModel.onClose = { [weak self] in
                self?.toggleShowDeck(nil)
            }
            showDeckModel.onSetControlParam = { [weak self] nodeName, paramName, value in
                view.setNodeParam(nodeName, paramName, value)
                self?.refreshDeck()
                self?.refreshInspector()
                self?.refreshStudio()
            }
            showDeckModel.onResetControlParam = { [weak self] nodeName, paramName in
                view.resetNodeParam(nodeName, paramName)
                self?.refreshDeck()
                self?.refreshInspector()
                self?.refreshStudio()
            }
            showDeckModel.onSetControlMacro = { [weak self] macroName, val in
                _ = try? view.setMacro(macroName, val)
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onToggleControlPin = { [weak self] nodeName, paramName in
                _ = view.controlSurface.togglePin(node: nodeName, param: paramName)
                view.saveWorkspaceControlSurface()
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onTogglePresentationPane = { [weak self] nodeName in
                _ = view.controlSurface.togglePresentationMode(node: nodeName)
                view.saveWorkspaceControlSurface()
                self?.refreshDeck()
                self?.refreshInspector()
            }
            showDeckModel.onSetSurfaceScope = { [weak self] scope in
                view.controlSurface.scope = scope
                view.saveWorkspaceControlSurface()
                self?.refreshDeck()
            }
            showDeckModel.onSelectNode = { [weak self] nodeName in
                view.selectPane(named: nodeName)
                self?.refreshDeck()
                self?.refreshInspector()
                self?.refreshStudio()
            }
            showDeckModel.onChangeTab = { [weak self] _ in
                self?.refreshDeck()
                self?.refreshStudio()
            }
            self.showDeckModel = showDeckModel
            view.onDeckChanged = { [weak self] in self?.refreshDeck() }
            let vaultHost = NSHostingView(rootView: VaultBrowserView(model: vaultModel))
            let left = LeftPanel(panes: NSHostingView(rootView: PanesList(model: studioModel)), search: panel, vault: vaultHost)
            left.desiredPanesHeight = { [weak studioModel] in
                guard let studioModel, studioModel.panesOpen else { return 29 }
                return 29 + 6 + CGFloat(max(1, studioModel.panes.count)) * 31
            }
            left.isPanesOpen = { [weak studioModel] in studioModel?.panesOpen ?? true }
            studioModel.onLayoutChange = { [weak left] in left?.needsLayout = true }
            let patchbayHost = PatchbayHostingView(model: patchbayModel)
            let boardHost = MoodboardHostingView(model: moodboardModel)
            let stageHost = Stage3DContainerView(model: stage3DModel)
            self.stage3DHost = stageHost
            let glassHost = GlassHostingView(model: patchbayModel)
            wirePatchbayCallbacks(view)
            wireMoodboardCallbacks(view)
            wireStage3DCallbacks(view)
            wireVaultCallbacks(view)
            let content = ContentView(canvas: view, patchbay: patchbayHost, board: boardHost, stage: stageHost, glassOverlay: glassHost,
                                      left: left, inspector: NSHostingView(rootView: InspectorView(model: inspectorModel)),
                                      deck: DeckHostingView(model: showDeckModel),
                                      status: NSHostingView(rootView: StatusBar(model: statusModel)),
                                      toolbar: NSHostingView(rootView: StudioToolbar(model: studioModel)))
            content.palette.onClose = { [weak self, weak view] in
                guard let self, let view else { return }
                let responder: NSResponder = view.focused.flatMap { view.editors[$0]?.textView } ?? view
                self.window?.makeFirstResponder(responder)
            }
            if config.studioLayout {
                // Panels open and laid out before the canvas joins the window: its first terminal
                // starts then, at its final size (a resize just after makes zsh print a stray %).
                content.showsToolbar = true
                content.left.isHidden = false
                content.inspector.isHidden = false
                content.frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
                content.layoutSubtreeIfNeeded()
            }
            window.contentView = content
            self.content = content
            self.window = window
            styleChrome(config)
            applyWindowChrome(config)
            window.center()
            self.window = window; self.view = view; self.content = content
            applyStudio(config.studioLayout, atLaunch: true)
            window.initialFirstResponder = view  // the terminal, not the toolbar's tempo box
            window.makeFirstResponder(view)

            if let showManifestURL {
                launchKioskShow(from: showManifestURL)
            } else if debugRun == nil, config.reopenLastWorkspace,
                      let lastPath = UserDefaults.standard.string(forKey: "krama.lastShowManifest"),
                      FileManager.default.isReadableFile(atPath: lastPath) {
                launchKioskShow(from: URL(fileURLWithPath: lastPath))
            }
            if let debugRun {
                window.orderFront(nil)  // visible, but does not take the keyboard
                runDebug(view, debugRun.seconds, debugRun.output)
            } else {
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                NSApp.activate(ignoringOtherApps: true)
                scheduleAutomaticUpdateChecks()
            }
        } catch {
            FileHandle.standardError.write(Data("Krama: \(error)\n".utf8))
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// A code editor with unsaved changes stops the first Quit and says so in its status line.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if view?.editors.values.contains(where: { !$0.mayClose() }) == true { return .terminateCancel }
        if view?.config.confirmCloseLastPane == true, (view?.hasActiveOutput == true || view?.isRecording == true) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Quit Krama?"
            alert.informativeText = "An external Output window or movie recording is currently active."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        return .terminateNow
    }

    /// Krama > Settings...: a floating window. Every change applies at once and is saved
    /// to the config file.
    @objc func showSettings(_ sender: Any?) { openSettings(takeFocus: true) }

    private func refreshSettingsStatus() {
        guard let view, let model = settings?.model else { return }
        model.oscStatus = view.oscStatus
        model.oscQueryStatus = view.oscQueryStatus
        model.mqttStatus = view.mqtt.status
        model.mqttTopics = view.mqtt.subscriptions
        model.serialPorts = SerialParser.discoverPorts()
        model.serialConnected = view.serialIO.connectedPorts
        model.mcpHostedServers = mcpHost.configs.map { cfg in
            let state = mcpHost.isConnected(named: cfg.name) ? "connected" : "idle"
            let count = mcpHost.descriptorsByServer[cfg.name]?.count ?? 0
            return "\(cfg.name) (\(state), \(count) tools)"
        }
        model.runtimeStatuses = mcpHost.runtimes.allStatuses().map { st in
            "\(st.kind.rawValue) \(st.pinnedVersion): \(st.installed ? "installed" : "not downloaded")"
        }
        model.activeBridges = AppBridgePresets.all.map { p in
            let on = activeBridgeNamespaces.contains(p.id)
            return "\(p.displayName) (\(p.controlKind.rawValue) + \(p.textureRoute.rawValue))\(on ? " ●" : "")"
        }
        model.midiDevices = view.midi?.devices ?? []
        model.midiMoved = Array((view.midi?.moved ?? []).prefix(5))
        model.gamepadDevices = view.gamepad.devices
        model.gamepadMoved = Array(view.gamepad.moved.prefix(5))
        model.syphonServers = SyphonDirectory.servers().map { $0.appName.isEmpty ? $0.name : "\($0.appName) — \($0.name)" }
        model.ndiAvailable = NDIRuntime.shared.isNativeLoaded
        model.ndiStatus = NDIRuntime.shared.statusMessage
        model.screenCaptureGranted = LiveAppNode.hasScreenCapturePermission
        model.displays = OutputNode.listDisplays()
    }

    var lastConfigMTime: Date?

    private func configFileMTime() -> Date? {
        let path = configPath(createIfMissing: false)
        return (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    func applyNewConfig(_ new: KramaConfig, saveToFile: Bool = false) {
        guard let view else { return }
        let resolved = new.theme == .system ? new.withTheme(.system, darkMode: macOSIsDark()) : new
        let wasStudio = view.config.studioLayout
        let prevVaultFolders = view.config.vaultFolders
        view.apply(resolved)
        server?.eventsEnabled = resolved.agentEvents
        registry.allowExternal = resolved.agentsAllowExternal
        registry.mcpEnabled = resolved.mcpServerEnabled
        if wasStudio != resolved.studioLayout { applyStudio(resolved.studioLayout) }
        if prevVaultFolders != resolved.vaultFolders { reindexVault() }
        content?.panel.setShowsGrid(resolved.searchDefaultGrid)
        refreshSettingsStatus()
        styleChrome(resolved)
        applyWindowChrome(resolved)
        refreshStage3D()
        settings?.model.config = resolved
        if saveToFile {
            let path = configPath(createIfMissing: true)
            do {
                try resolved.tomlText.write(toFile: path, atomically: true, encoding: .utf8)
                lastConfigMTime = configFileMTime()
                configLoadWarning = nil
                settings?.model.status = "Saved"
            } catch {
                settings?.model.status = "Could not save: \(error.localizedDescription)"
            }
        }
        refreshStudio()
        refreshInspector()
        refreshPatchbay()
    }

    func pollConfigLiveReload() {
        guard let mtime = configFileMTime(), mtime != lastConfigMTime else { return }
        lastConfigMTime = mtime
        let loaded = loadConfig(createIfMissing: false)
        if let warning = loaded.warning {
            configLoadWarning = warning
            settings?.model.status = warning
            return
        }
        configLoadWarning = nil
        applyNewConfig(loaded.config, saveToFile: false)
    }

    func openSettings(takeFocus: Bool, section: SettingsSection? = nil) {
        guard let view else { return }
        if let settings {
            if let section { settings.model.selectedSection = section }
            refreshSettingsStatus()
            takeFocus ? settings.window.makeKeyAndOrderFront(nil) : settings.window.orderFront(nil)
            return
        }
        let model = SettingsModel(config: view.config, path: configPath(createIfMissing: true))
        if let section { model.selectedSection = section }
        if let warning = configLoadWarning { model.status = warning }
        model.oscStatus = view.oscStatus
        model.oscQueryStatus = view.oscQueryStatus
        model.mqttStatus = view.mqtt.status
        model.mqttTopics = view.mqtt.subscriptions
        model.serialPorts = SerialParser.discoverPorts()
        model.serialConnected = view.serialIO.connectedPorts
        model.mcpHostedServers = mcpHost.configs.map { cfg in
            let state = mcpHost.isConnected(named: cfg.name) ? "connected" : "idle"
            let count = mcpHost.descriptorsByServer[cfg.name]?.count ?? 0
            return "\(cfg.name) (\(state), \(count) tools)"
        }
        model.runtimeStatuses = mcpHost.runtimes.allStatuses().map { st in
            "\(st.kind.rawValue) \(st.pinnedVersion): \(st.installed ? "installed" : "not downloaded")"
        }
        model.activeBridges = AppBridgePresets.all.map { p in
            let on = activeBridgeNamespaces.contains(p.id)
            return "\(p.displayName) (\(p.controlKind.rawValue) + \(p.textureRoute.rawValue))\(on ? " ●" : "")"
        }
        model.displays = OutputNode.listDisplays()
        model.updateStatus = updateState.statusMessage
        model.isCheckingUpdates = updateState.isChecking
        model.onChange = { [weak self] new in
            self?.applyNewConfig(new, saveToFile: true)
        }
        model.onReindexVault = { [weak self] in
            self?.reindexVault()
        }
        model.onCheckForUpdates = { [weak self] in
            self?.performUpdateCheck(manual: true)
        }
        model.onTypePath = { [weak self, weak model] in
            guard let self, let model, let view = self.view else { return }
            if view.typeIntoTerminal(shellQuoted(model.path) + " ") {
                model.status = "Path typed in the terminal"
                self.window?.makeKeyAndOrderFront(nil)        // so you can keep typing the command
                self.window?.makeFirstResponder(view)
            } else {
                model.status = "No terminal open to type into"
            }
        }
        let window = NSPanel(contentViewController: NSHostingController(rootView: SettingsView(model: model, fonts: SettingsView.monospacedFamilies(including: view.config.terminal.fontFamily))))
        window.title = "krama Settings"
        window.appearance = view.config.terminal.background.isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        window.styleMask = [.titled, .closable, .fullSizeContentView]  // full-size title bar and buttons; a utility style shrinks them
        window.titlebarAppearsTransparent = true
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.center()
        takeFocus ? window.makeKeyAndOrderFront(nil) : window.orderFront(nil)
        DispatchQueue.main.async { window.makeFirstResponder(nil) }  // no box takes the keyboard (and highlights its number) on opening
        settings = (window, model)
        refreshSettingsStatus()
    }

    /// Show or hide the search panel; the keyboard goes to its search field while it is open.
    @objc func toggleSearch(_ sender: Any?) {
        guard let content else { return }
        setLeftPanel(open: content.left.isHidden, focusSearch: true)
    }

    /// Show or hide the left sidebar (panes list and search) without stealing terminal focus.
    @objc func toggleSidebar(_ sender: Any?) {
        guard let content else { return }
        setLeftPanel(open: content.left.isHidden, focusSearch: false)
    }

    /// Toggle studio layout from the View menu and persist the setting.
    @objc func toggleStudioLayout(_ sender: Any?) {
        guard let view else { return }
        var c = view.config
        c.studioLayout.toggle()
        applyNewConfig(c, saveToFile: true)
    }

    @objc func editFocusedShaderCode(_ sender: Any?) { view?.editFocusedShaderCode(sender) }
    @objc func soloFocusedPane(_ sender: Any?) { view?.soloFocusedPane(sender) }
    @objc func minimizeFocusedPane(_ sender: Any?) { view?.minimizeFocusedPane(sender) }
    @objc func sendContextToAgent(_ sender: Any?) { view?.sendContextToAgent() }
    @objc func askAgentInEditor(_ sender: Any?) { view?.askAgentInEditor() }

    /// `Cmd+K`: toggle the centered command palette over the canvas.
    @objc func toggleCommandPalette(_ sender: Any?) {
        guard let content, let view else { return }
        if !content.palette.isHidden {
            content.palette.close()
            return
        }
        var items: [CommandPalette.Item] = []
        for s in view.paletteSettings() {
            items.append(CommandPalette.Item(
                title: "\(s.nodeName).\(s.setting)",
                detail: "Current: \(s.value) — type a new value after space to set",
                badge: "Setting",
                run: { [weak self, weak view] arg in
                    guard let view else { return }
                    if !arg.isEmpty {
                        _ = try? view.edit(s.nodeName, s.setting, arg)
                        self?.refreshInspector()
                        self?.refreshStudio()
                    } else if self?.content?.inspector.isHidden == true {
                        self?.toggleInspector(nil)
                    }
                }
            ))
        }
        let passTargets = view.focusedPassTargets()
        if !passTargets.isEmpty {
            items.append(CommandPalette.Item(title: "Pass: Final Output", detail: "Show final composite pass of the focused shader", badge: "Pass") { [weak self, weak view] _ in
                view?.selectFocusedPass(nil)
                self?.refreshInspector()
            })
            for target in passTargets {
                items.append(CommandPalette.Item(title: "Pass: \(target)", detail: "Solo intermediate pass target \(target)", badge: "Pass") { [weak self, weak view] _ in
                    view?.selectFocusedPass(target)
                    self?.refreshInspector()
                })
            }
        }
        for (name, val) in view.macros.sorted(by: { $0.key < $1.key }) {
            items.append(CommandPalette.Item(
                title: "macro.\(name)",
                detail: "Current: \(String(format: "%.2f", val)) — type 0...1 after space to set",
                badge: "Macro",
                run: { [weak self, weak view] arg in
                    guard let view, let v = Double(arg) else { return }
                    _ = try? view.setMacro(name, v)
                    self?.refreshInspector()
                }
            ))
        }
        items.append(CommandPalette.Item(
            title: "New Macro…",
            detail: "Type <name> [0...1] after space to create or update a virtual macro",
            badge: "Macro",
            run: { [weak self, weak view] arg in
                guard let view else { return }
                let parts = arg.split(separator: " ", omittingEmptySubsequences: true)
                if parts.isEmpty {
                    _ = view.typeIntoTerminal("krm macro ")
                } else {
                    let val = parts.count > 1 ? (Double(parts[1]) ?? 0.5) : 0.5
                    _ = try? view.setMacro(String(parts[0]), val)
                    self?.refreshInspector()
                }
            }
        ))
        for patch in view.patches.patches {
            items.append(CommandPalette.Item(
                title: "Unpatch \(patch.target)",
                detail: "Driven by \(patch.source)",
                badge: "Patch",
                run: { [weak self, weak view] _ in
                    _ = try? view?.unpatch(patch.target)
                    self?.refreshInspector()
                }
            ))
        }
        items.append(contentsOf: [
            CommandPalette.Item(title: "Tap Tempo", detail: "Tap to set clock tempo (current: \(Int(view.bpm.rounded())) BPM)", badge: "Clock") { [weak self, weak view] _ in
                guard let self, let view else { return }
                if let bpm = self.tapTempo.tap(at: CACurrentMediaTime()) { view.bpm = bpm.rounded() }
                self.refreshInspector()
                self.refreshStudio()
            },
            CommandPalette.Item(title: "Set Tempo…", detail: "Type BPM (20–300) after space (current: \(Int(view.bpm.rounded())))", badge: "Clock") { [weak self, weak view] arg in
                guard let view else { return }
                if let bpm = Double(arg), (20...300).contains(bpm) {
                    view.bpm = bpm
                    self?.refreshInspector()
                    self?.refreshStudio()
                } else {
                    _ = view.typeIntoTerminal("krm tempo ")
                }
            },
            CommandPalette.Item(title: "Fork Focused Pane", detail: "Clone the focused shader, image, video, or document to a new file beside the original", badge: "Edit") { [weak self, weak view] arg in
                guard let view, let id = view.focused, let name = view.nodeName(id) else { return }
                _ = try? view.forkShader(name, out: arg.isEmpty ? nil : arg)
                self?.refreshInspector()
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "New Starter Shader…", detail: "Type filename after space (default .\(view.config.codeDefaultFormat)) to create and preview", badge: "Shader") { [weak self, weak view] arg in
                guard let view else { return }
                let trimmed = arg.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    _ = view.typeIntoTerminal("krm new ")
                } else {
                    let dest = trimmed.hasPrefix("/") ? trimmed : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(trimmed).path
                    if let created = try? view.newShader(path: dest) {
                        _ = try? view.preview(path: created)
                        self?.refreshInspector()
                        self?.refreshStudio()
                    }
                }
            },
            CommandPalette.Item(title: "Take Snapshot", detail: "Save a snapshot of the focused pane (type optional name after space)", badge: "History") { [weak self, weak view] arg in
                guard let view, let id = view.focused else { return }
                _ = view.takeSnapshot(id, reason: "saved", name: arg.isEmpty ? nil : arg)
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "Revert Last Setting Change", detail: "Undo recent setting changes (type step count after space)", badge: "History") { [weak self, weak view] arg in
                _ = try? view?.revertSettings(steps: max(1, Int(arg) ?? 1))
                self?.refreshInspector()
                self?.refreshStudio()
            },
        ])
        for entry in view.history.entries.suffix(8).reversed() {
            items.append(CommandPalette.Item(
                title: "Restore Snapshot #\(entry.number): \(entry.node)",
                detail: entry.name ?? entry.reason,
                badge: "History",
                run: { [weak self, weak view] _ in
                    _ = try? view?.restore(entry.number)
                    self?.refreshInspector()
                    self?.refreshStudio()
                }
            ))
        }
        for row in view.paneRows() {
            items.append(CommandPalette.Item(
                title: row.minimized ? "Restore \(row.name)" : "Select \(row.name)",
                detail: "\(row.kind) pane" + (row.selected ? " · selected" : ""),
                badge: "Pane",
                run: { [weak self, weak view] _ in
                    view?.selectPane(named: row.name)
                    self?.refreshInspector()
                    self?.refreshStudio()
                }
            ))
        }
        items.append(contentsOf: [
            CommandPalette.Item(title: "Solo / Unsolo Focused Pane", detail: "Show only the focused pane, or restore all panes", badge: "View") { [weak self, weak view] _ in
                view?.soloFocusedPane(nil)
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Minimize Focused Pane", detail: "Minimize the focused pane to the bottom strip", badge: "View") { [weak self, weak view] _ in
                view?.minimizeFocusedPane(nil)
                self?.refreshStudio()
            },
            CommandPalette.Item(title: view.showModeState.isActive ? "Show Mode: Exit (Confirm)" : "Show Mode: Enter Live Lock", detail: "Lock destructive edits, hide code editors, prevent sleep (⇧⌘↩)", badge: "Show") { [weak self] _ in self?.toggleShowMode(nil) },
            CommandPalette.Item(title: "Toggle Search & Panes", detail: "Show or hide the left sidebar and focus search (Cmd+Shift+F)", badge: "View") { [weak self] _ in self?.toggleSearch(nil) },
            CommandPalette.Item(title: "Toggle Search Grid / List View", detail: "Switch Spotlight Search between list and thumbnail grid", badge: "Search") { [weak content] _ in content?.panel.toggleMode() },
            CommandPalette.Item(title: "Toggle Inspector", detail: "Show or hide the Inspector panel (Cmd+I)", badge: "View") { [weak self] _ in self?.toggleInspector(nil) },
            CommandPalette.Item(title: "Toggle Studio Layout", detail: "Switch studio toolbar and sidebars on or off", badge: "View") { [weak self] _ in self?.toggleStudioLayout(nil) },
            CommandPalette.Item(title: "Edit Shader Code", detail: "Open or focus the shader code editor (Cmd+E)", badge: "View") { [weak view] _ in view?.editFocusedShaderCode(nil) },
            CommandPalette.Item(title: "Send Context to Agent", detail: "Insert @sel pane context at the terminal prompt (Cmd+Shift+A)", badge: "Agent") { [weak view] _ in view?.sendContextToAgent() },
            CommandPalette.Item(title: "Ask Agent to Rewrite…", detail: "Open the inline AI prompt in the focused code editor (Cmd+Shift+K)", badge: "Agent") { [weak view] _ in view?.askAgentInEditor() },
            CommandPalette.Item(title: "Launch Agent (\(view.config.agentsDefault))", detail: "Start default AI agent in a new pane (type prompt or agent name after space)", badge: "Agent") { [weak view] arg in
                guard let view else { return }
                let trimmed = arg.trimmingCharacters(in: .whitespaces)
                if KramaConfig.agentNames.contains(trimmed) {
                    _ = try? view.startAgent(trimmed, prompt: nil, folder: nil)
                } else {
                    _ = try? view.startAgent(view.config.agentsDefault, prompt: trimmed.isEmpty ? nil : trimmed, folder: nil)
                }
            },
            CommandPalette.Item(title: "Settings…", detail: "Open Krama Settings (Cmd+,)", badge: "App") { [weak self] _ in self?.showSettings(nil) },
            CommandPalette.Item(title: "Toggle Publish to Syphon on Current Pane", detail: "Broadcast or stop broadcasting the focused pane as a Syphon server", badge: "Sharing") { [weak self, weak view] _ in
                guard let view else { return }
                let on = (try? view.inspect("@sel")) != nil
                if on {
                    let current = view.paletteSettings().first(where: { $0.setting == "publish_syphon" })?.value == "true"
                    _ = try? view.edit("@sel", "publish_syphon", current ? "false" : "true")
                    self?.refreshInspector()
                    self?.refreshSettingsStatus()
                }
            },
            CommandPalette.Item(title: "New Syphon In…", detail: "Type server name after space to receive live frames via Syphon", badge: "Syphon") { [weak self, weak view] arg in
                guard let view else { return }
                _ = try? view.openSyphonIn(server: arg.trimmingCharacters(in: .whitespaces))
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New Syphon Out…", detail: "Create a Syphon Out sink (optionally type server name after space)", badge: "Syphon") { [weak self, weak view] arg in
                guard let view else { return }
                _ = try? view.openSyphonOut(serverName: arg.trimmingCharacters(in: .whitespaces))
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New NDI In…", detail: "Type NDI source name after space to receive NDI/loopback frames", badge: "NDI") { [weak self, weak view] arg in
                guard let view else { return }
                _ = try? view.openNDIIn(source: arg.trimmingCharacters(in: .whitespaces))
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New NDI Out…", detail: "Create an NDI Out sink (optionally type stream name after space)", badge: "NDI") { [weak self, weak view] arg in
                guard let view else { return }
                _ = try? view.openNDIOut(streamName: arg.trimmingCharacters(in: .whitespaces))
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New Live Window Capture…", detail: "Type app name, title, or pid:<id> after space to capture a desktop window", badge: "Capture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if q.isEmpty {
                    _ = view.typeIntoTerminal("krm capture ")
                } else {
                    _ = try? view.captureWindow(target: q)
                    self?.refreshStudio()
                    self?.refreshInspector()
                }
            },
            CommandPalette.Item(title: "New External Output…", detail: "Open an Output pane on a display index (1, 2…) or window", badge: "Output") { [weak self, weak view] arg in
                guard let view else { return }
                _ = try? view.openOutput(target: arg.trimmingCharacters(in: .whitespaces))
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: view.isRecording ? "Stop Recording Movie" : "Start Recording Canvas Movie (ProRes)",
                                detail: "Record any node or full canvas on GPU to ~/Movies", badge: "Record") { [weak self, weak view] arg in
                guard let view else { return }
                if view.isRecording {
                    _ = try? view.stopRecording()
                } else {
                    let q = arg.trimmingCharacters(in: .whitespaces)
                    _ = try? view.startRecording(nodeName: q.isEmpty ? nil : q)
                }
                if let sm = self?.statusModel { view.fillStatus(sm) }
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Run Pipe Expression…", detail: "Type stage |> stage pipeline after space (e.g. syphon:TD |> isf:bloom.fs |> ndi:Stage1)", badge: "Pipe") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if q.isEmpty {
                    _ = view.typeIntoTerminal("krm pipe '")
                } else {
                    _ = try? view.runPipe(expression: q)
                    self?.refreshStudio()
                    self?.refreshInspector()
                }
            },
            CommandPalette.Item(title: "Toggle Show Deck", detail: "Show or hide the Phase 6.2 Layers & Clips Show Deck (⌘4)", badge: "Deck") { [weak self] _ in
                self?.toggleShowDeck(nil)
            },
            CommandPalette.Item(title: "Toggle Control Surface", detail: "Show or hide the MIDI / OSC / Macro Control Surface (⌘5)", badge: "View") { [weak self] _ in
                self?.toggleControlSurface(nil)
            },
            CommandPalette.Item(title: "Toggle Show Mode", detail: "Enter or exit distraction-free performance Show Mode (⌘↩)", badge: "View") { [weak self] _ in
                self?.toggleShowMode(nil)
            },
            CommandPalette.Item(title: "Toggle Left Sidebar", detail: "Show or hide the left Studio / Vault sidebar", badge: "View") { [weak self] _ in
                self?.toggleSidebar(nil)
            },
            CommandPalette.Item(title: "Toggle Studio Layout", detail: "Toggle compact vs. full Studio layout chrome", badge: "View") { [weak self] _ in
                self?.toggleStudioLayout(nil)
            },
            CommandPalette.Item(title: "Edit Shader Code", detail: "Open or focus the live shader editor for the selected shader node (⌘E)", badge: "Shader") { [weak view] _ in
                view?.editFocusedShaderCode(nil)
            },
            CommandPalette.Item(title: "Solo / Unsolo Focused Pane", detail: "Temporarily maximize the focused pane across the canvas", badge: "View") { [weak self, weak view] _ in
                view?.soloFocusedPane(nil)
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Workbench Lens", detail: "Switch to Lens 1: Workbench tiled canvas (⌘1)", badge: "Lens") { [weak self] _ in
                self?.switchLens(.workbench)
            },
            CommandPalette.Item(title: "Patchbay Lens", detail: "Switch to Lens 2: Interactive node graph & signal Patchbay (⌘2)", badge: "Lens") { [weak self] _ in
                self?.switchLens(.patchbay)
            },
            CommandPalette.Item(title: "Moodboard Lens", detail: "Switch to Board Lens: Images, clips, swatches, notes & colour sampling (⌘3)", badge: "Lens") { [weak self] _ in
                self?.switchLens(.board)
            },
            CommandPalette.Item(title: "3D Stage Lens", detail: "Switch to 3D Stage Lens: 3D models, shapes, clones, arrays, gizmos & 4-View (⌘6)", badge: "Lens") { [weak self] _ in
                self?.switchLens(.stage3d)
            },
            CommandPalette.Item(title: "3D Stage: Toggle Four-View Split", detail: "Toggle Perspective / Top / Front / Right quad viewport in 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.switchLens(.stage3d)
                self?.stage3DModel.fourView.toggle()
            },
            CommandPalette.Item(title: "3D Stage: Cycle Tone Mapping (ACES / AgX / None)", detail: "Cycle final 3D Stage HDR tone mapping curve after Bloom (ACES -> Three.js AgX -> None)", badge: "3D Stage") { [weak self, weak view] _ in
                guard let self, let view else { return }
                self.switchLens(.stage3d)
                let modes = KramaConfig.stageTonemappingModes
                let idx = modes.firstIndex(where: { $0.caseInsensitiveCompare(view.config.stageTonemapping) == .orderedSame }) ?? 0
                let next = modes[(idx + 1) % modes.count]
                self.stage3DModel.onSetTonemapMode?(next)
            },
            CommandPalette.Item(title: "3D Stage: Toggle HDR Bloom", detail: "Toggle Jimenez 2014 physically-based HDR bloom in the 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.switchLens(.stage3d)
                self?.stage3DModel.onToggleSatinBloom?()
            },
            CommandPalette.Item(title: "3D Stage: Frame Selection / Scene", detail: "Frame selected 3D objects (or whole scene) in the 3D Stage camera", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onFrameSelection?()
            },
            CommandPalette.Item(title: "3D Stage: Toggle Turntable", detail: "Start or stop continuous camera turntable rotation in 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onToggleTurntable?()
            },
            CommandPalette.Item(title: "3D Stage: Capture AOV Passes (Depth, Normal, Edge, ID)", detail: "Export Depth, Normal, Edge, and Cryptomatte/ID PNGs from 3D Stage", badge: "3D Stage") { [weak self] _ in
                guard let self, let view = self.view else { return }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-passes-\(Int(Date().timeIntervalSince1970))")
                let visible = view.allPanes.compactMap { view.panes[$0] as? Model3DNode }.filter { !self.stage3DModel.hiddenModelIDs.contains($0.id) }
                if let paths = try? PassNode.captureAllPasses(context: view.context, models: visible, camera: self.stage3DCamera, directory: dir) {
                    self.stage3DModel.commandStatus = "saved \(paths.count) passes -> \(dir.lastPathComponent)"
                    NSWorkspace.shared.activateFileViewerSelecting(paths.values.map(URL.init(fileURLWithPath:)))
                }
            },
            CommandPalette.Item(title: "3D Stage: Open 3D Model…", detail: "Open .usd, .obj, .gltf, .glb, .ply, .stl, .3dm, .step, .iges, or .splat", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onOpenModelFile?()
            },
            CommandPalette.Item(title: "Transport: Play / Pause Master Clock", detail: "Toggle the global Master Clock play/pause state", badge: "Clock") { [weak self, weak view] _ in
                view?.toggleTransport()
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Transport: Reset Master Clock", detail: "Reset Master Clock time, beats, and frame counter to 0", badge: "Clock") { [weak self, weak view] _ in
                view?.resetMasterClock()
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "New Shape 2D", detail: "Add unified GPU SDF Shape 2D node (Circle, Rectangle, Polygon, Ring, Line, Star)", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "shape2d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Color Node", detail: "Add solid RGBA Color texture generator node", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "color", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Mask Node", detail: "Add Texture Mask node (Luminance/Alpha/RGB matte, clip, gamma, premultiply)", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "mask", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Noise Node (1D / 2D)", detail: "Add procedural Perlin / Simplex / Cellular GPU Noise node", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "noise", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Ramp Node (Gradient / LUT)", detail: "Add RGBA procedural gradient & texture LUT Ramp node", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "ramp", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Feedback Node (Trails / Echo)", detail: "Add 16-bit ping-pong GPU feedback with decay, zoom, rotate, drift, and hue shift", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "feedback", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Transform 2D Node (Tile / Mirror / Clamp)", detail: "Add 3x3 GPU affine 2D transform (translate, rotate, scale, pivot, flip, Tile/Mirror/Clamp edges)", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "transform", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Level Node (Linear HDR Grade)", detail: "Add linear HDR brightness, exposure, contrast, gamma, saturation, hue, and black/white levels", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "level", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Blur Node (MPS Gaussian)", detail: "Add Apple MPSImageGaussianBlur node (GPU-tuned any-radius HDR Gaussian blur)", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "blur", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Switch Node (8-Input Router)", detail: "Route one of 8 texture inputs by index (zero-copy cut or smooth fractional crossfade)", badge: "Composite") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "switch", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Displace Node (UV Warp / Map)", detail: "Displace texture UVs from a wired map (RG, Luminance, Gradient) or built-in procedural noise", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "displace", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Edge Node (MPS Sobel)", detail: "Detect edges with Apple MPSImageSobel with gain, threshold, tint, and overlay", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "edge", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Key Node (Chroma / Luma)", detail: "Chroma screen keyer with despill and Rec.709 Luma keyer with optional background composite", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "key", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New LUT Node (.cube 3D)", detail: "Load an Adobe .cube 3D LUT or built-in film preset with hardware trilinear Metal sampling", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "lut", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Audio Bands + Beat Node (vDSP FFT)", detail: "8-band log FFT analyzer + spectral-flux onset/beat detector (Audio Node, Mic, or Test Beat)", badge: "Audio") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "audio-bands", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Blend Node", detail: "Add 16-bit float Blend compositor (14 modes, optional mask, HDR unclamped)", badge: "Composite") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "blend", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Shape 3D", detail: "Add procedural 3D mesh node (Box, Sphere, Plane, Cylinder, Cone, Torus, Capsule, Polyhedron)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "shape3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Text 3D (Extruded)", detail: "Add extruded 3D typography node powered by SatinCore triangulator", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "text3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Camera 3D (Perspective / Ortho)", detail: "Add virtual Camera 3D node (Orbit/Free, Perspective/Ortho, FOV, Roll, Focus) for multi-camera Render 3D switching", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "cam3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Light 3D (Dir / Point / Spot)", detail: "Add real-time Directional, Point, or Spot light with shadows & gobo input", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "light3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Environment (HDRI / Skybox)", detail: "Add procedural or custom HDRI IBL + Skybox dome environment node", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "env3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Material PBR (Satin)", detail: "Add Satin PhysicalMaterial PBR node (clearcoat, glass transmission, IOR, subsurface, sheen, 6 maps)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "mat3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Point Material (Points / Sprites)", detail: "Add GPU Point Material node (Circle/Soft/Ring/Square/Star, gradient, glow, blend, sprite input) for Particles 3D", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "pointmat", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Render 3D (Satin PBR + AOV)", detail: "Add Patchbay Satin PBR render engine outputting Beauty, Depth, Normal, Albedo & Emissive + Post-FX", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "render3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "3D Stage: Toggle Satin SSAO", detail: "Toggle XeGTAO screen-space ambient occlusion in Satin PBR 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onToggleSatinSSAO?()
            },
            CommandPalette.Item(title: "3D Stage: Toggle Satin DoF", detail: "Toggle Bokeh depth of field in Satin PBR 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onToggleSatinDoF?()
            },
            CommandPalette.Item(title: "3D Stage: Toggle Satin Skybox", detail: "Toggle HDRI environment skybox dome behind Satin PBR 3D Stage", badge: "3D Stage") { [weak self] _ in
                self?.stage3DModel.onToggleSatinSkybox?()
            },
            CommandPalette.Item(title: "New Displace 3D Node (Noise / Map / Audio)", detail: "Push mesh vertices with 3D FBM noise, live texture heightmaps, or audio FFT spectrum", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "displace3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Trail / Tube 3D Node", detail: "Generate live 3D ribbons, tubes, point trails, or sweep/revolve sculptures", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "trail3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Raymarch SDF Node", detail: "Analytic SDF metaballs, Mandelbulb, Menger sponge, and gyroids with real scene depth", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "raymarch", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Outline Node (Jump Flood / Toon)", detail: "GPU Jump Flood silhouette glow, crisp outlines, and depth-based toon crease edges", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "outline", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Merge 3D Node", detail: "Combine multiple 3D shapes, models, clones, particles, and Gaussian splats into one geometry wire", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "merge3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Clone Node (GPU Instance)", detail: "Add GPU hardware instancing Clone node (Grid, Line, Radial, Scatter, On Target, up to 1M+)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "clone", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Array 3D Node", detail: "Add cumulative stepped Array 3D mesh modifier (caps, center pivot, vertex welding, UV offset)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "array3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Particles 3D Node (GPU Sim)", detail: "Add GPU compute particle system (emit shapes, life, forces, analytic curl noise, colliders, depth collision, flocking)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "particles3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay(); self?.refreshStage3D()
            },
            CommandPalette.Item(title: "New Pass 3D Node (AOV)", detail: "Add Depth / Normal / Edge / Cryptomatte ID AOV pass generator node", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "pass3d", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Gaussian Splat Node", detail: "Add real-time 3D Gaussian Splatting viewer node (.splat or procedural cloud)", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "splat", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Draft Node (Hidden-Line / CAD)", detail: "Add technical hidden-line drafting node with SVG, PDF & G-code export", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "draft", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Stage Node (Venue & Projectors)", detail: "Add 3D venue model with live GPU projective-texture virtual projectors", badge: "Spatial") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "stage", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Value Node", detail: "Add typed constant Value node (Float, Int, Bool, Vec2, Vec3, Color, String) with Min/Max bounds", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "value", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Random Node", detail: "Add deterministic seeded Random signal node (Uniform/Gaussian, Smooth, Quantize, Clock/Trigger/Static)", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "random", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Time Node (Master Clock)", detail: "Add Master Clock Time signal node (seconds, beats, frames, beat_phase, bar_phase)", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "time", name: q.isEmpty ? nil : q) {
                    view.selectPane(named: name)
                }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New ISF Shader (.fs)", detail: "Create a starter ISF fragment shader node with live editing", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "shader-fs", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New GLSL Shader (.glsl)", detail: "Create a starter GLSL shader node with live editing", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "shader-glsl", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Metal Shader (.metal)", detail: "Create a starter Metal MSL shader node with live editing", badge: "Texture") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "shader-metal", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Open Shader File…", detail: "Open an existing .fs, .glsl, .metal, or .frag shader file as a node", badge: "Texture") { [weak self, weak view] _ in
                view?.addPatchbayMenuNode("shader-file")
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Open Video / Image…", detail: "Open a video or image file (.mov, .mp4, .png, .jpg, .webp…) as a node", badge: "Texture") { [weak self, weak view] _ in
                view?.addPatchbayMenuNode("media")
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Open Audio File…", detail: "Open an audio file (.wav, .mp3, .aiff, .m4a, .flac) with FFT & RMS analysis", badge: "Audio") { [weak self, weak view] _ in
                view?.addPatchbayMenuNode("audio")
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Open Document (.txt / .md / .pdf)…", detail: "Open a text, Markdown, or PDF document on the canvas", badge: "Data") { [weak self, weak view] _ in
                view?.addPatchbayMenuNode("document")
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New LFO Generator", detail: "Add Sine/Triangle/Saw/Square/Noise LFO signal generator node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "lfo", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Beat Clock", detail: "Add BPM beat clock & bar-phase signal node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "clock", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Step Sequencer (8)", detail: "Add 8-step rhythmic parameter sequencer node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "sequencer", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Math Node", detail: "Add signal Math operator node (add, sub, mul, div, mod, pow, min, max)", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "math", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Map Node (Remap Range)", detail: "Remap a signal from [in_min, in_max] to [out_min, out_max] with clamp and curves", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "map", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Counter Node", detail: "Count rising-edge triggers with wrap, clamp, ping-pong, or reset", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "counter", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Compare Node", detail: "Compare signals A vs B (>, >=, <, <=, ==, !=) to 0/1 gate", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "compare", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Gate Node", detail: "Route one signal to out0..out3 (Fabric GateNode) or open/close pass gate", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "gate", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Sample & Hold Node", detail: "Sample an input signal on trigger/level and hold until next sample or reset", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "sample-hold", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Delay Node (Ring Buffer)", detail: "Delay a signal by N frames (0..600) with optional echo feedback and mix", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "delay", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New OSC Out (UDP)", detail: "Send signal values over UDP as OSC float, int, bool, or trigger messages", badge: "I/O") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "osc-out", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New MIDI Out (CoreMIDI)", detail: "Send CC, Note On/Off, Pitch Bend, or Program Change over CoreMIDI", badge: "I/O") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "midi-out", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New DMX / Art-Net Out (UDP)", detail: "Send 512-channel Art-Net OpDmx frames over UDP (port 6454) from spreads or faders", badge: "I/O") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "dmx", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Smoother Node", detail: "Add signal lag / low-pass Smoother node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "smooth", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Threshold Trigger", detail: "Add rising/falling Threshold Trigger pulse node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "trigger", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Envelope Follower", detail: "Add attack/release Envelope Follower signal node", badge: "Control") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "envelope", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New 1D Spread (vvvv)", detail: "Add multi-value 1D Spread signal array generator", badge: "Data") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "spread", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Vision Optical-Flow Tracker", detail: "Add live Vision optical-flow motion tracking node", badge: "Vision") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "vision", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New Pd Patch (.pd)", detail: "Add Pure Data (.pd) synthesis / audio patch node", badge: "Audio") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "pd", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New HTTP JSON Request", detail: "Add live polling HTTP JSON data-source node", badge: "Data") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "http", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "New CSV / JSON Data Table", detail: "Add tabular CSV / JSON dataset lookup node", badge: "Data") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                if let name = try? view.addPhase7Node(kind: "data-table", name: q.isEmpty ? nil : q) { view.selectPane(named: name) }
                self?.refreshStudio(); self?.refreshInspector(); self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Draft: Export Focused Sheet to PDF…", detail: "Export the focused DraftNode hidden-line drawing as a vector PDF", badge: "Draft") { [weak view] _ in
                guard let view, let fid = view.focused, let draft = view.panes[fid] as? DraftNode else { return }
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.pdf]
                panel.nameFieldStringValue = "krama-draft.pdf"
                if panel.runModal() == .OK, let url = panel.url { try? draft.exportPDF(to: url) }
            },
            CommandPalette.Item(title: "Draft: Export Focused Sheet to SVG…", detail: "Export the focused DraftNode hidden-line drawing as a vector SVG", badge: "Draft") { [weak view] _ in
                guard let view, let fid = view.focused, let draft = view.panes[fid] as? DraftNode else { return }
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.svg]
                panel.nameFieldStringValue = "krama-draft.svg"
                if panel.runModal() == .OK, let url = panel.url { try? draft.exportSVG(to: url) }
            },
            CommandPalette.Item(title: "Draft: Export Focused Sheet to G-code…", detail: "Generate plotter/CNC G-code toolpaths from the focused DraftNode", badge: "Draft") { [weak view] _ in
                guard let view, let fid = view.focused, let draft = view.panes[fid] as? DraftNode else { return }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "krama-draft.gcode"
                if panel.runModal() == .OK, let url = panel.url { try? draft.exportGCode(to: url) }
            },
            CommandPalette.Item(title: "Moodboard: Auto Arrange", detail: "Organize Moodboard groups and cards into a clean grid", badge: "Board") { [weak self, weak view] _ in
                view?.moodboard.autoArrange()
                self?.refreshBoard()
            },
            CommandPalette.Item(title: "Bypass Focused Node", detail: "Toggle bypass on the selected node in graph evaluation", badge: "Patchbay") { [weak self, weak view] _ in
                guard let view, let fid = view.focused else { return }
                try? view.setBypass(fid, !view.patchbayState.bypassed.contains(fid))
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Freeze Focused Node", detail: "Freeze or unfreeze the selected node's current frame", badge: "Patchbay") { [weak self, weak view] _ in
                guard let view, let fid = view.focused else { return }
                try? view.setFreeze(fid, !view.patchbayState.frozen.contains(fid))
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Pin Focused Node to Glass", detail: "Float the selected node across all lenses on Layer 3 Glass", badge: "Glass") { [weak self, weak view] _ in
                guard let view, let fid = view.focused else { return }
                try? view.setPinToGlass(fid, !view.patchbayState.pinnedToGlass.contains(fid))
                self?.refreshStudio()
            },
            CommandPalette.Item(title: "Add Signal / Data Node…", detail: "Type kind after space (value, random, time, lfo, math, smooth, trigger, sequencer, clock, spread, data-table, http, pd, vision)", badge: "Node") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                _ = try? view.addPhase7Node(kind: q.isEmpty ? "lfo" : q)
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "Export Patchbay Script to Clipboard", detail: "Generate executable `krm` batch script from current graph (krm studio export-script)", badge: "Script") { [weak self, weak view] _ in
                guard let view, let script = try? view.exportStudioScript() else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(script, forType: .string)
                view.patchbayState.logCommand("krm studio export-script  # copied to clipboard", source: "palette")
                self?.refreshPatchbay()
            },
            CommandPalette.Item(title: "Save Workspace (.studio.toml)…", detail: "Save nodes, wires, patches, cues, theme & terminal state (⇧⌘S)", badge: "Studio") { [weak self] _ in
                self?.saveWorkspaceDialog(nil)
            },
            CommandPalette.Item(title: "Open Workspace (.studio.toml)…", detail: "Load a saved .studio.toml workspace (⌘O)", badge: "Studio") { [weak self] _ in
                self?.openWorkspaceDialog(nil)
            },
            CommandPalette.Item(title: "New Starter Workspace…", detail: "Type template name after space: blank, shader-lab, live-vj, projection", badge: "Studio") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces).lowercased()
                _ = try? view.newWorkspace(template: q.isEmpty ? "shader-lab" : q)
                self?.refreshInspector()
                self?.refreshStudio()
                self?.refreshPatchbay()
                self?.refreshDeck()
            },
            CommandPalette.Item(title: "Reload Theme & config.toml", detail: "Re-read config.toml and apply theme + colors immediately (krm theme reload)", badge: "Theme") { [weak self] _ in
                self?.lastConfigMTime = nil
                self?.pollConfigLiveReload()
            },
            CommandPalette.Item(title: "New Mix Node…", detail: "Open a multi-layer MixNode compositor with blend modes & crossfade", badge: "Mix") { [weak self, weak view] arg in
                guard let view else { return }
                let n = Int(arg.trimmingCharacters(in: .whitespaces))
                _ = try? view.openMix(layers: n)
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "Deck: Take Preview to Program", detail: "Commit Preview bus onto live Program output", badge: "Deck") { [weak self, weak view] _ in
                view?.deckTakePreview()
                self?.refreshDeck()
            },
            CommandPalette.Item(title: "Cue: Next Cue", detail: "Fire the next cue in the Cue Stack with timed parameter crossfade", badge: "Cue") { [weak self, weak view] _ in
                _ = view?.cueNext()
                self?.refreshDeck()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "Cue: Capture Current Look", detail: "Save current visual parameters into a new cue (type name after space)", badge: "Cue") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                _ = view.captureCue(name: q.isEmpty ? nil : q, fade: nil)
                self?.refreshDeck()
            },
            CommandPalette.Item(title: "New Cue Stack Node", detail: "Open a live CueNode visual display on the canvas", badge: "Cue") { [weak self, weak view] _ in
                guard let view else { return }
                _ = try? view.openCueNode()
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New Terminal", detail: "Open a new login shell terminal pane on the canvas (⌘D)", badge: "Shell") { [weak self, weak view] _ in
                guard let view else { return }
                view.splitRight(nil)
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "New Surface Warp Node", detail: "Open a projection-mapping SurfaceNode with quad/mesh warp, Bezier masks & slice groups", badge: "Map") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespaces)
                _ = try? view.openSurface(aspect: q.isEmpty ? nil : q)
                self?.refreshStudio()
                self?.refreshInspector()
            },
            CommandPalette.Item(title: "Vault: Open Asset Browser", detail: "Show indexed shaders, media, audio, LUTs, models & studios in sidebar", badge: "Vault") { [weak self] _ in
                self?.switchLens(.vault)
            },
            CommandPalette.Item(title: "Vault: Reindex Library", detail: "Rescan configured Vault folders & captures under Application Support", badge: "Vault") { [weak self] _ in
                self?.reindexVault()
            },
            CommandPalette.Item(title: "Vault: Capture Screen Region", detail: "Screenshot a region straight into Vault (and add to Moodboard)", badge: "Vault") { [weak self] _ in
                self?.captureRegionInteractive()
            },
            CommandPalette.Item(title: "Web: Open Browser / Local GUI", detail: "Open a KramaWeb pane (URL, local .html/.json, Shadertoy, or JS ↔ bus UI)", badge: "Web") { [weak self, weak view] arg in
                guard let view else { return }
                let q = arg.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try? view.openWeb(target: q.isEmpty ? "krama://welcome" : q)
                self?.switchLens(.workbench)
                self?.refreshStudio()
                self?.refreshInspector()
            },
        ])
        for bItem in view.moodboard.items.prefix(20) {
            items.append(CommandPalette.Item(
                title: "Board: \(bItem.title)",
                detail: bItem.filePath ?? bItem.colorHex ?? (bItem.noteText ?? bItem.kind.rawValue),
                badge: "Board",
                run: { [weak self, weak view] _ in
                    if let path = bItem.filePath {
                        _ = try? view?.preview(path: path)
                        self?.switchLens(.workbench)
                    } else {
                        self?.moodboardModel.selectedIDs = [bItem.id]
                        self?.switchLens(.board)
                    }
                    self?.refreshInspector()
                    self?.refreshStudio()
                }
            ))
        }
        for srv in SyphonDirectory.servers().prefix(15) {
            let label = srv.appName.isEmpty ? srv.name : "\(srv.appName) — \(srv.name)"
            items.append(CommandPalette.Item(
                title: "Syphon In: \(label)",
                detail: "Connect to active Syphon server",
                badge: "Syphon",
                run: { [weak self, weak view] _ in
                    _ = try? view?.openSyphonIn(server: srv.name.isEmpty ? srv.appName : srv.name)
                    self?.refreshStudio()
                    self?.refreshInspector()
                }
            ))
        }
        for win in LiveAppNode.listWindows().prefix(30) {
            let titleText = win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)"
            items.append(CommandPalette.Item(
                title: "Capture Window: \(titleText)",
                detail: "\(win.width)×\(win.height) · pid \(win.pid)",
                badge: "Capture",
                run: { [weak self, weak view] _ in
                    _ = try? view?.captureWindow(target: "wid:\(win.windowID)")
                    self?.refreshStudio()
                    self?.refreshInspector()
                }
            ))
        }
        for url in content.panel.results.prefix(25) {
            items.append(CommandPalette.Item(
                title: "Open \(url.lastPathComponent)",
                detail: url.path,
                badge: "File",
                run: { [weak self, weak view] _ in
                    _ = try? view?.preview(path: url.path)
                    self?.refreshInspector()
                    self?.refreshStudio()
                }
            ))
        }
        for spec in registry.specs where spec.name != "commands" {
            items.append(CommandPalette.Item(
                title: "krm \(spec.name)",
                detail: spec.summary,
                badge: "Command",
                run: { [weak self] arg in self?.runPaletteCommand(spec, arg: arg) }
            ))
        }
        content.palette.liveSearchProvider = { [weak self, weak view] query in
            guard let self else { return [] }
            var dynamic: [CommandPalette.Item] = []
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("krama://") || lower.hasPrefix("web:") {
                let rawTarget = lower.hasPrefix("web:") ? String(trimmed.dropFirst(4)) : trimmed
                dynamic.append(CommandPalette.Item(
                    title: "Open in KramaWeb: \(rawTarget)",
                    detail: "Launch URL/web pane inside Krama",
                    badge: "Web",
                    run: { [weak self, weak view] _ in
                        guard let view else { return }
                        _ = try? view.openWeb(target: rawTarget)
                        self?.switchLens(.workbench)
                        self?.refreshStudio()
                        self?.refreshInspector()
                    }
                ))
            }
            let matches = self.vaultStore.search(VaultQuery(text: query), limit: trimmed.isEmpty ? 10 : 30)
            return dynamic + matches.map { asset in
                var metaBits: [String] = [asset.kind.rawValue.uppercased()]
                if let bpm = asset.bpm { metaBits.append("\(Int(bpm.rounded()))bpm") }
                if !asset.tags.isEmpty { metaBits.append(asset.tags.map { "#\($0)" }.joined(separator: " ")) }
                metaBits.append((asset.path as NSString).abbreviatingWithTildeInPath)
                return CommandPalette.Item(
                    title: asset.fileName,
                    detail: metaBits.joined(separator: " · "),
                    badge: "Vault",
                    run: { [weak self, weak view] _ in
                        guard let view else { return }
                        if asset.kind == .workspace {
                            _ = try? view.loadWorkspace(from: asset.path)
                        } else {
                            _ = try? view.preview(path: asset.path)
                            self?.switchLens(.workbench)
                        }
                        self?.refreshInspector()
                        self?.refreshStudio()
                        self?.refreshPatchbay()
                        self?.refreshDeck()
                    }
                )
            }
        }
        content.palette.applyTheme(view.config, darkMode: macOSIsDark())
        content.palette.open(items: items)
    }

    private func runPaletteCommand(_ spec: CommandSpec, arg: String) {
        guard let view else { return }
        if spec.params.isEmpty {
            let cmdName = spec.name
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.registry.callAsync(cmdName, [:])
                } catch let err as CommandError {
                    self.view?.patchbayState.logCommand("# palette error (\(cmdName)): \(err.message)")
                } catch {
                    self.view?.patchbayState.logCommand("# palette error (\(cmdName)): \(error.localizedDescription)")
                }
                self.refreshInspector()
                self.refreshStudio()
                self.refreshPatchbay()
                self.refreshVault()
            }
            return
        }
        if !arg.isEmpty, spec.params.filter(\.required).count <= 1, let first = spec.params.first {
            var parsed: [String: JSONValue] = [:]
            switch first.kind {
            case .string, .path: parsed[first.name] = .string(arg)
            case .number:
                if let n = Double(arg) { parsed[first.name] = .number(n) }
            case .bool:
                if arg == "true" || arg == "false" { parsed[first.name] = .bool(arg == "true") }
            }
            if !parsed.isEmpty {
                let cmdName = spec.name
                let cmdArgs = parsed
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await self.registry.callAsync(cmdName, cmdArgs)
                    } catch let err as CommandError {
                        self.view?.patchbayState.logCommand("# palette error (\(cmdName)): \(err.message)")
                    } catch {
                        self.view?.patchbayState.logCommand("# palette error (\(cmdName)): \(error.localizedDescription)")
                    }
                    self.refreshInspector()
                    self.refreshStudio()
                    self.refreshPatchbay()
                    self.refreshVault()
                }
                return
            }
        }
        _ = view.typeIntoTerminal("krm \(spec.name) " + (arg.isEmpty ? "" : "\(arg) "))
    }

    /// Open or close the left panel (panes list and search); the keyboard goes to the search
    /// field when asked, and back to the canvas when it closes.
    func setLeftPanel(open: Bool, focusSearch: Bool) {
        guard let content, let window else { return }
        content.left.isHidden = !open
        content.needsLayout = true
        if !open || focusSearch { window.makeFirstResponder(open ? content.panel.field : content.canvas) }
        studioModel?.searchOpen = open
    }

    /// The studio layout on or off (KRAMA_SPEC.md Phase 3b step 3). On: the toolbar, the left
    /// panel and the inspector (the window opens big enough for them). Off: just the panes.
    func applyStudio(_ on: Bool, atLaunch: Bool = false) {
        guard let content, window != nil else { return }
        content.showsToolbar = on
        if on {
            if content.left.isHidden { setLeftPanel(open: true, focusSearch: false) }
            if content.inspector.isHidden { toggleInspector(nil) } else if atLaunch { inspectorVisibilityChanged() }  // opened before launch
        } else if !atLaunch {
            if !content.left.isHidden { setLeftPanel(open: false, focusSearch: false) }
            if !content.inspector.isHidden { toggleInspector(nil) }
        }
        refreshStudio()
    }

    @objc func newMixNode(_ sender: Any?) {
        guard let view else { return }
        let previous = view.focused
        if let mixName = try? view.openMix() {
            if let prevID = previous, view.canSendToOutput(prevID), let prevName = view.nodeName(prevID) {
                _ = try? view.connect(prevName, to: mixName, input: "layer1")
            }
            view.selectPane(named: mixName)
        }
        refreshInspector()
        refreshStudio()
    }

    @objc func toggleShowDeck(_ sender: Any?) {
        guard let content else { return }
        if !content.deck.isHidden && showDeckModel?.dockTab == .surface {
            showDeckModel?.dockTab = .deck
            refreshDeck()
            refreshStudio()
            return
        }
        content.deck.isHidden.toggle()
        content.needsLayout = true
        syncDeckTimer()
        refreshStudio()
    }

    @objc func toggleControlSurface(_ sender: Any?) {
        guard let content else { return }
        if !content.deck.isHidden && showDeckModel?.dockTab == .surface {
            content.deck.isHidden = true
            content.needsLayout = true
            syncDeckTimer()
            refreshStudio()
            return
        }
        openControlSurface()
    }

    func openControlSurface() {
        guard let content else { return }
        if showDeckModel?.dockTab == .deck {
            showDeckModel?.dockTab = .surface
        }
        if content.deck.isHidden {
            content.deck.isHidden = false
            content.needsLayout = true
        }
        syncDeckTimer()
        refreshDeck()
        refreshStudio()
    }

    private func syncDeckTimer() {
        guard let content else { return }
        deckTimer?.invalidate()
        deckTimer = nil
        if !content.deck.isHidden {
            refreshDeck()
            deckTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDeck() }
            }
        }
    }

    func refreshDeck() {
        guard let model = showDeckModel, let view else { return }
        model.state = view.showDeck
        model.cueStack = view.cueStack
        model.timeline = view.timeline
        model.timelineCurrentValues = view.lastTimelineTrackValues
        let clockSnap = view.clockSnapshot()
        model.clockSource = clockSnap.source
        model.clockLocked = clockSnap.locked
        model.clockStatus = clockSnap.statusText
        model.clockTimecode = clockSnap.timecode.formatted
        model.clockLockTimeline = clockSnap.lockTimeline
        model.controlSurface = view.controlSurface
        let snapshots = view.controlSurfaceSnapshots()
        model.nodeSnapshots = snapshots.nodes
        model.controlDrives = snapshots.drives
        model.macros = view.macros
        model.busSources = view.inspectorDrives().sources
        model.bpm = view.bpm
        model.beatPosition = view.deckCurrentBeat()
        model.programOnOutput = view.deckProgramOnOutput
        model.availablePanes = view.paneRows()
            .filter { $0.kind != "terminal" && $0.kind != "code" && $0.kind != "output" }
            .map(\.name)
        if content?.deck.isHidden == false {
            let thumbs = view.deckThumbnails()
            model.programPreview = thumbs.program
            model.previewMonitor = thumbs.preview
        }
    }

    /// The panes list, the tempo and which panels are open, for the toolbar and the list.
    func refreshStudio() {
        guard let model = studioModel, let view, let content else { return }
        let rows = view.paneRows()
        if rows != model.panes { model.panes = rows }
        if model.bpm != view.bpm { model.bpm = view.bpm }
        model.canUndo = view.canUndoSettings
        model.canRedo = view.canRedoSettings
        model.beatPhase = view.masterClock.beatPhase
        model.transportPlaying = view.masterClock.isPlaying
        model.transportTime = view.masterClock.formattedTime
        model.transportSpeed = view.masterClock.speed
        let clockSnap = view.clockSnapshot()
        model.clockSource = clockSnap.source
        model.clockLocked = clockSnap.locked
        model.clockTimecode = clockSnap.timecode.formatted
        model.clockStatus = clockSnap.statusText
        model.clockLockTimeline = clockSnap.lockTimeline
        model.midiClockOut = clockSnap.midiClockOut
        model.ltcNodeName = clockSnap.ltcNodeName
        model.audioNodeNames = rows.filter { $0.kind == "audio" || $0.kind == "audiobands" }.map(\.name)
        model.searchOpen = !content.left.isHidden
        model.inspectorOpen = !content.inspector.isHidden
        model.activeLens = view.patchbayState.activeLens
        model.boardFloating = isFloatingBoardOpen
        let dockVisible = !content.deck.isHidden
        let tab = showDeckModel?.dockTab ?? .deck
        model.deckOpen = dockVisible && (tab == .deck || tab == .split || tab == .timeline)
        model.surfaceOpen = dockVisible && (tab == .surface || tab == .split)
        model.hasOutput = view.hasActiveOutput
        model.outputBlackout = view.isOutputBlackout
        model.isRecording = view.isRecording
        model.showMode = view.showModeState.isActive
        if content.showsStage { refreshStage3D() }
        content.left.needsLayout = true
    }

    @objc func toggleShowMode(_ sender: Any?) {
        guard let view else { return }
        if !view.showModeState.isActive {
            setShowMode(true)
            return
        }
        guard view.config.showModeConfirmUnlock else {
            setShowMode(false)
            return
        }
        // Spec §12.3 / §12.5: turning Show Mode off requires a second confirm.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Exit Show Mode?"
        alert.informativeText = "Live show safeguards are active (code editors hidden, terminals read-only, destructive graph edits locked, sleep disabled)."
        alert.addButton(withTitle: "Stay Locked")
        alert.addButton(withTitle: "Unlock Show Mode")
        if alert.runModal() == .alertSecondButtonReturn {
            setShowMode(false)
        }
    }

    func setShowMode(_ enabled: Bool, kiosk: Bool = false) {
        guard let view else { return }
        view.showModeState.isActive = enabled
        if kiosk {
            view.showModeState.isKiosk = true
        } else if !enabled {
            view.showModeState.isKiosk = false
        }
        registry.showModeLocked = enabled
        registry.showModeAllowList = view.showModeState.allowList
        view.setEditorsHidden(enabled)

        if enabled {
            if showModeActivity == nil {
                showModeActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                    reason: "Krama Show Mode"
                )
            }
            if preShowConfig == nil { preShowConfig = view.config }
            if !view.config.terminal.background.isDark || view.config.theme != .dark {
                let stage = view.config.withTheme(.dark, darkMode: true)
                view.apply(stage)
                styleChrome(stage)
            }
            view.showModeNotice = view.showModeState.isKiosk ? "Kiosk Watchdog Active" : "⇧⌘↩ to exit"
        } else {
            if let activity = showModeActivity {
                ProcessInfo.processInfo.endActivity(activity)
                showModeActivity = nil
            }
            kioskTimer?.invalidate()
            kioskTimer = nil
            kioskWatchdog = nil
            kioskExpectedOutput = false
            if let prev = preShowConfig {
                var restored = view.config.withTheme(prev.theme, darkMode: macOSIsDark())
                if prev.theme == .custom {
                    restored.terminal.foreground = prev.terminal.foreground
                    restored.terminal.background = prev.terminal.background
                    restored.terminal.selection = prev.terminal.selection
                }
                view.apply(restored)
                styleChrome(restored)
                preShowConfig = nil
            }
            view.showModeNotice = ""
        }

        view.emitShowModeEvent(enabled)
        if let sm = statusModel { view.fillStatus(sm) }
        refreshStudio()
        refreshInspector()
        refreshDeck()
    }

    private func launchKioskShow(from manifestURL: URL) {
        guard let view else { return }
        UserDefaults.standard.set(manifestURL.path, forKey: "krama.lastShowManifest")
        do {
            let text = try String(contentsOf: manifestURL, encoding: .utf8)
            let manifest = try ShowManifest(toml: text, baseURL: manifestURL)
            if let theme = manifest.theme {
                let themed = view.config.withTheme(theme, darkMode: macOSIsDark())
                view.apply(themed)
                styleChrome(themed)
            }
            if let bpm = manifest.bpm { view.bpm = bpm }
            view.showDeck.blindPreview = manifest.blindPreview

            if let pipeExpr = manifest.pipe {
                _ = try view.runPipe(expression: pipeExpr, forceDryRun: false)
            } else if let file = manifest.file {
                _ = try view.preview(path: file)
            }

            if !manifest.cues.isEmpty {
                for entry in manifest.cues {
                    _ = view.captureCue(name: entry.name, fade: entry.fade, deckColumn: entry.deckColumn)
                }
                if let startCue = manifest.startCue {
                    _ = try? view.cueGo(query: "\(startCue)", fade: 0)
                } else {
                    _ = try? view.cueGo(query: "1", fade: 0)
                }
                if content?.deck.isHidden == true { toggleShowDeck(nil) }
            }

            kioskExpectedOutput = manifest.fullscreenOutput
            kioskDisplayIndex = manifest.displayIndex
            if manifest.fullscreenOutput {
                view.recoverKioskOutput(displayIndex: manifest.displayIndex)
            }
            if manifest.lock {
                setShowMode(true, kiosk: true)
            }

            let interval = manifest.watchdogSeconds ?? view.config.showModeWatchdogSeconds
            kioskWatchdog = KioskWatchdog(intervalSeconds: interval, startTime: CACurrentMediaTime())
            kioskTimer?.invalidate()
            kioskTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.runKioskWatchdogTick() }
            }
            window?.title = "krama — \(manifest.name) [Kiosk]"
        } catch {
            FileHandle.standardError.write(Data("Krama --show \(manifestURL.path): \(error)\n".utf8))
            view.showModeNotice = "Show manifest error: \(error)"
            setShowMode(true, kiosk: true)
        }
    }

    private func runKioskWatchdogTick() {
        guard let view, view.config.showModeWatchdogRecover, var wd = kioskWatchdog else { return }
        let action = wd.evaluate(
            now: CACurrentMediaTime(),
            frameCount: view.renderedFrameCount,
            expectsOutput: kioskExpectedOutput,
            outputActive: view.hasActiveOutput
        )
        kioskWatchdog = wd
        switch action {
        case .healthy:
            break
        case .recoverOutput:
            view.recoverKioskOutput(displayIndex: kioskDisplayIndex)
            FileHandle.standardError.write(Data("Krama watchdog: recovered closed output window (#\(wd.outputRecoveryCount))\n".utf8))
        case .recoverRenderStall:
            view.recoverKioskRenderStall()
            FileHandle.standardError.write(Data("Krama watchdog: nudged stalled display link (#\(wd.stallRecoveryCount))\n".utf8))
        }
        let recTotal = wd.outputRecoveryCount + wd.stallRecoveryCount
        view.showModeNotice = recTotal == 0 ? "Watchdog OK" : "Watchdog OK · \(recTotal) rec"
        if let sm = statusModel { view.fillStatus(sm) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let lensKeyMonitor {
            NSEvent.removeMonitor(lensKeyMonitor)
            self.lensKeyMonitor = nil
        }
        kioskTimer?.invalidate()
        kioskTimer = nil
        if let activity = showModeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            showModeActivity = nil
        }
        if view?.isRecording == true { _ = try? view?.stopRecording() }
        view?.stopOSCQuery()
        view?.mqtt.disconnect()
        view?.activeDraftStreamTask?.cancel()
        view?.activeDraftStreamTask = nil
        view?.activeDraftStreamPort = nil
        view?.serialIO.disconnectAll()
        mcpHost.disconnectAll()
        server?.stop()
    }

    private func registerCommands(_ view: CanvasView) {
        view.mcpBusValuesProvider = { [weak self] addr in self?.mcpHost.busValues[addr] }
        view.selectedMoodboardIDsProvider = { [weak self] in self?.moodboardModel.selectedIDs ?? [] }
        view.onMoodboardMutated = { [weak self, weak view] in
            guard let self, let view else { return }
            self.moodboardModel.state = view.moodboard
            self.refreshStudio()
        }
        view.onExecuteAIStudioActions = { [weak self, weak view] actions, preferredShaderPath in
            guard let self, let view else { return AgentNode.ActionExecutionReport() }
            return await self.executeLocalAIActions(actions, preferredShaderPath: preferredShaderPath, in: view)
        }
        view.commandCatalogProvider = { [weak self] in
            guard let self else { return "" }
            return self.registry.specs
                .filter { LocalAIActionParser.safeCommands.contains($0.name) }
                .map { spec in
                    let params = spec.params.map { p in
                        let req = p.required ? "" : "?"
                        return "\(p.name)\(req):\(p.kind.rawValue)"
                    }.joined(separator: ", ")
                    return "- `krm \(spec.name)` (\(params)): \(spec.summary)"
                }
                .joined(separator: "\n")
        }
        view.onAIStateChanged = { [weak self] in
            self?.refreshInspector()
            self?.refreshPatchbay()
            self?.refreshStudio()
        }
        registerGraphCommands(view)
        registerSignalCommands(view)
        registerMediaIOCommands(view)
        registerShowAndStageCommands(view)
        registerPhase7Commands(view)
        registerPhase10Commands(view)
        registerPhase12Commands(view)
    }

    private func runDebug(_ view: CanvasView, _ seconds: Double, _ output: URL) {
        func type1(_ s: String) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: window?.windowNumber ?? 0, context: nil, characters: s,
                                               charactersIgnoringModifiers: s, isARepeat: false,
                                               keyCode: s == "\r" ? 36 : s == " " ? 49 : 0) else { return }
            view.keyDown(with: event)
        }
        func type(_ text: String) { for ch in text + "\r" { type1(String(ch)) } }
        let scripted = debugScripted
        func at(_ fraction: Double, _ step: @escaping @MainActor () -> Void) {
            guard scripted || fraction >= 1 else { return }  // idle mode keeps only the final snapshot
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * fraction) { step() }
        }
        at(0.20) { type("clear") }
        at(0.25) { type("echo pane-one typed-by-keys") }
        at(0.35) { view.splitRight(nil) }
        at(0.50) { type("clear") }
        at(0.55) { type("echo pane-two alpha beta") }
        at(0.65) { [weak self] in self?.window?.setContentSize(NSSize(width: 1000, height: 400)) }
        at(0.75) { type("stty size") }
        at(0.80) {
            // Double-click the word "alpha" (row 1 is the echo output; "pane-two " is 9 cells).
            if let pixel = view.debugPixel(cellX: 11, cellY: 1) {
                view.pointer(.press, .left, atPixel: pixel, count: 2)
                view.pointer(.release, .left, atPixel: pixel)
            }
            print("selected: \(view.focusedSession?.selectedText() ?? "<nothing>")")
        }
        // What a dead key does: a pending accent is shown underlined, then the composed
        // letter replaces it. Plain typing afterwards must still work.
        at(0.82) {
            for ch in "echo caf" { type1(String(ch)) }
            view.setMarkedText("\u{00B4}", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            print("composing: \(view.hasMarkedText())")
        }
        at(0.84) {
            view.insertText("\u{00E9}", replacementRange: NSRange(location: NSNotFound, length: 0))
            print("composing after commit: \(view.hasMarkedText())")
            type("")
        }
        // Ask for mouse reports as vim and htop do; cat -v then shows what a click sends.
        at(0.86) { type("printf '\\033[?1000h\\033[?1006h'; cat -v") }
        at(0.94) {
            print("program wants mouse: \(view.focusedSession?.wantsMouse ?? false)")
            if let pixel = view.debugPixel(cellX: 2, cellY: 0) {
                view.pointer(.press, .left, atPixel: pixel)
                view.pointer(.release, .left, atPixel: pixel)
            }
        }
        if let term = ProcessInfo.processInfo.environment["KRAMA_DEBUG_SEARCH"], let content {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.3) { [weak self] in
                self?.toggleSearch(nil)
                content.panel.field.stringValue = term
                content.panel.search(term)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.8) {
                let results = content.panel.results
                print("search '\(term)': \(results.count) results; first: \(results.prefix(3).map(\.lastPathComponent))")
                if let first = results.first {
                    // Drop it in the middle of the canvas, as a drag from the panel would.
                    let middle = CGPoint(x: view.bounds.midX * 2, y: view.bounds.midY * 2)
                    print("drop types paths by default here: \(view.dropTypesPaths(optionHeld: false)), with Option: \(view.dropTypesPaths(optionHeld: true))")
                    print("drop opens a preview: \(view.drop([first], atPixel: middle, typePaths: false))")
                    // With Option: the quoted path is typed into the terminal under the pointer.
                    print("option-drop types the path: \(view.drop([first], atPixel: CGPoint(x: 40, y: 40), typePaths: true))")
                }
                try? content.panel.savePNG(to: output.deletingPathExtension().appendingPathExtension("panel.png"))
            }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_PANEL_DRAG"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.6) { [weak self] in
                guard let self, let content = self.content else { return }
                self.toggleSearch(nil); self.toggleInspector(nil)
                var c = view.config; c.resizableSplits = false; view.apply(c); self.styleChrome(c)
                content.layoutSubtreeIfNeeded()
                print("open:            \(content.debugWidths)")
                let drag = { (from: CGFloat, to: CGFloat) in
                    let started = content.beginEdgeDrag(at: NSPoint(x: from, y: content.bounds.midY))
                    content.continueEdgeDrag(to: NSPoint(x: to, y: content.bounds.midY))
                    content.mouseUp(with: NSEvent())
                    return started
                }
                let edge = ContentView.panelWidth
                print("setting off, drag: \(drag(edge, 400) ? "started" : "ignored"); \(content.debugWidths)")
                c.resizableSplits = true; view.apply(c); self.styleChrome(c)
                print("setting on, drag:  \(drag(edge, 400) ? "started" : "ignored"); \(content.debugWidths)")
                print("search narrower:   \(drag(320, 220) ? "started" : "ignored"); \(content.debugWidths)")
                let right = content.bounds.width - ContentView.inspectorWidth
                print("inspector narrower: \(drag(right, right + 80) ? "started" : "ignored"); \(content.debugWidths)")
                print("search too narrow: \(drag(220, 50) ? "started" : "ignored"); \(content.debugWidths)")
                c.resizableSplits = false; view.apply(c); self.styleChrome(c); content.layoutSubtreeIfNeeded()
                print("setting off again: \(content.debugWidths)")
            }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_DIVIDER"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.7) {
                var c = view.config; c.resizableSplits = false; view.apply(c)
                print("fixed mode, drag ignored: \(view.debugDragFirstDivider(toFraction: 0.3))")
                c.resizableSplits = true; view.apply(c)
                print("resizable, after drag: \(view.debugDragFirstDivider(toFraction: 0.3))")
            }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_INSPECTOR"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.6) { [weak self] in
                self?.toggleInspector(nil)
                view.debugClickFirstPreview()
                guard let model = self?.inspectorModel else { return }
                print("inspector shows: \(model.name) (\(model.kind)), local \(model.localGroups.map(\.0)), global \(model.globalGroups.map(\.0))")
                // Sections to open for the snapshot, e.g. "local,local/Shader,global,global/Image".
                if let keys = ProcessInfo.processInfo.environment["KRAMA_DEBUG_INSPECTOR_OPEN"] {
                    model.open = Set(keys.split(separator: ",").map(String.init))
                }
                model.onSet?("saturation", .float(0))
                model.onSet?("rotate", .string("90"))
                print("after setting from the inspector: saturation \(String(describing: model.values["saturation"])), rotate \(String(describing: model.values["rotate"]))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.8) { [weak self] in
                guard let inspector = self?.content?.inspector, let rep = inspector.bitmapImageRepForCachingDisplay(in: inspector.bounds) else { return }
                inspector.cacheDisplay(in: inspector.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: output.deletingPathExtension().appendingPathExtension("inspector.png"))
            }
        }
        if let points = ProcessInfo.processInfo.environment["KRAMA_DEBUG_SCROLL_DOC"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.85) { view.debugScrollFirstDocument(by: CGFloat(points)) }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_MOVE_SCREEN"] != nil {
            // Move this test window to a screen with another pixel density, if there is one.
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.3) { [weak self] in
                guard let window = self?.window, let here = window.screen?.backingScaleFactor else { return }
                print("before move: \(view.debugScaleReport())")
                guard let other = NSScreen.screens.first(where: { $0.backingScaleFactor != here }) else {
                    print("no screen with another pixel density is connected"); return
                }
                window.setFrameOrigin(NSPoint(x: other.visibleFrame.midX - window.frame.width / 2,
                                              y: other.visibleFrame.midY - window.frame.height / 2))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.7) {
                print("after move: \(view.debugScaleReport())")
            }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_CLICK_PREVIEW"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.6) {
                print("before click: \(view.debugFocusedKind())")
                view.debugClickFirstPreview()
                print("after click on the preview: \(view.debugFocusedKind()); keys go to: \(view.focusedSession != nil ? "a terminal" : "nowhere")")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.75) {
                try? view.saveSnapshot(to: output.deletingPathExtension().appendingPathExtension("focused.png"))
                view.closeFocusedPane(nil)
                print("after Cmd+W: \(view.debugFocusedKind()); kinds left: \(view.debugKinds())")
            }
        }
        if ProcessInfo.processInfo.environment["KRAMA_DEBUG_SETTINGS"] != nil {
            // Open Settings and change values the way its controls do.
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.3) { [weak self] in
                self?.openSettings(takeFocus: false)
                guard let model = self?.settings?.model else { return }
                model.config.terminal.fontSize = 20
                model.config.dropAction = .preview
                model.choose(.retro)
                print("theme chosen: \(model.config.theme.title), background \(model.config.terminal.background.hex), app appearance \(NSApp.appearance?.name.rawValue ?? "follows macOS")")
                model.choose(.system)
                print("theme chosen: \(model.config.theme.title), app appearance \(NSApp.appearance?.name.rawValue ?? "follows macOS")")
                model.choose(.retro)
                print("settings status: \(model.status); window style: \(self?.settings?.window.styleMask.contains(.utilityWindow) == true ? "small utility" : "standard")")
                model.onTypePath?()
                print("after Type File Path: \(model.status)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 0.7) { [weak self] in
                guard let window = self?.settings?.window, let content = window.contentView,
                      let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: output.deletingPathExtension().appendingPathExtension("settings.png"))
            }
        }
        at(1.0) {
            print("scale: \(view.debugScaleReport())")
            if let viewMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "View" })?.submenu {
                viewMenu.update()
                print("View menu: \(viewMenu.items.map(\.title))")
            }
            if let text = view.debugPressFirstTag() { print("tag copies: \(text)") }
            do { try view.saveSnapshot(to: output) } catch { FileHandle.standardError.write(Data("Krama: \(error)\n".utf8)) }
            NSApp.terminate(nil)
        }
    }
}

/// Read the one settings file, ~/Library/Application Support/Krama/config.toml. When it
/// does not exist yet it is created from the commented defaults; after that Krama only
/// reads it. A broken file is reported and the defaults are used.
/// $KRAMA_CONFIG points at another file instead, for automated checks; nothing is created then.
func configPath(createIfMissing: Bool) -> String {
    let override = ProcessInfo.processInfo.environment["KRAMA_CONFIG"]
    let path = override ?? NSHomeDirectory() + "/" + KramaConfig.standardPath
    if createIfMissing, override == nil, !FileManager.default.fileExists(atPath: path) {
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try KramaConfig.template.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            FileHandle.standardError.write(Data("Krama: could not create \(path): \(error)\n".utf8))
        }
    }
    return path
}

func loadConfig(createIfMissing: Bool = true) -> (config: KramaConfig, warning: String?) {
    let path = configPath(createIfMissing: createIfMissing)
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return (KramaConfig(), nil) }
    do { return (try KramaConfig(toml: text), nil) } catch {
        let brokenPath = path + ".broken"
        try? FileManager.default.removeItem(atPath: brokenPath)
        try? FileManager.default.copyItem(atPath: path, toPath: brokenPath)
        let warning = "Config error (backup saved to config.toml.broken): \(error)"
        FileHandle.standardError.write(Data("Krama: \(path): \(error). Backup saved to \(brokenPath). Using default settings.\n".utf8))
        return (KramaConfig(), warning)
    }
}

@objc private protocol UndoRedoActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

@MainActor
func makeMenu() -> NSMenu {
    func menu(_ title: String, _ items: [(String, Selector, String)]) -> NSMenuItem {
        let item = NSMenuItem(), sub = NSMenu(title: title)
        for (name, action, key) in items {
            let entry = sub.addItem(withTitle: name, action: action, keyEquivalent: key)
            if name == "Show Mode" { entry.keyEquivalentModifierMask = [.command, .shift] }
        }
        item.submenu = sub
        return item
    }
    let main = NSMenu()
    let appItem = menu("Krama", [
        ("About Krama", #selector(AppDelegate.showAbout(_:)), ""),
        ("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:)), ""),
        ("Settings…", #selector(AppDelegate.showSettings(_:)), ","),
        ("Quit Krama", #selector(NSApplication.terminate(_:)), "q"),
    ])
    appItem.submenu?.insertItem(.separator(), at: 2)
    appItem.submenu?.insertItem(.separator(), at: 4)
    main.addItem(appItem)
    main.addItem(menu("File", [
        ("Save", #selector(CodeTextView.saveCode(_:)), "s"),  // code editors only
        ("Save Workspace…", #selector(AppDelegate.saveWorkspaceDialog(_:)), "S"),
        ("Open Workspace…", #selector(AppDelegate.openWorkspaceDialog(_:)), "o"),
    ]))
    main.addItem(menu("Edit", [
        ("Undo", #selector(UndoRedoActions.undo(_:)), "z"),
        ("Redo", #selector(UndoRedoActions.redo(_:)), "Z"),  // capital = with Shift
        ("Cut", #selector(NSText.cut(_:)), "x"),
        ("Copy", #selector(CanvasView.copy(_:)), "c"),
        ("Paste", #selector(CanvasView.paste(_:)), "v"),
        ("Select All", #selector(CanvasView.selectAll(_:)), "a"),
        ("Send Context to Agent", #selector(AppDelegate.sendContextToAgent(_:)), "A"),
        ("Ask Agent to Rewrite…", #selector(AppDelegate.askAgentInEditor(_:)), "K"),
    ]))
    main.addItem(menu("View", [
        ("Command Palette…", #selector(AppDelegate.toggleCommandPalette(_:)), "k"),
        ("Workbench Lens", #selector(AppDelegate.switchToWorkbenchLens(_:)), "1"),
        ("Patchbay Lens", #selector(AppDelegate.switchToPatchbayLens(_:)), "2"),
        ("Moodboard Lens", #selector(AppDelegate.switchToBoardLens(_:)), "3"),
        ("3D Stage Lens", #selector(AppDelegate.switchToStage3DLens(_:)), "6"),
        ("Search Files", #selector(AppDelegate.toggleSearch(_:)), "F"),  // capital = with Shift
        ("Left Sidebar", #selector(AppDelegate.toggleSidebar(_:)), ""),
        ("Inspector", #selector(AppDelegate.toggleInspector(_:)), "i"),
        ("Show Deck", #selector(AppDelegate.toggleShowDeck(_:)), "4"),
        ("Control Surface", #selector(AppDelegate.toggleControlSurface(_:)), "5"),
        ("Edit Shader Code", #selector(CanvasView.editFocusedShaderCode(_:)), "e"),
        ("Studio Layout", #selector(AppDelegate.toggleStudioLayout(_:)), ""),
        ("Show Mode", #selector(AppDelegate.toggleShowMode(_:)), "\r"),
    ]))
    main.addItem(menu("Shell", [
        ("Split Right", #selector(CanvasView.splitRight(_:)), "d"),
        ("Split Down", #selector(CanvasView.splitDown(_:)), "D"),  // capital = with Shift
        ("Arrange Binary Tree", #selector(CanvasView.arrangeBinaryTree(_:)), "b"),
        ("New Mix Node", #selector(AppDelegate.newMixNode(_:)), "M"),
        ("Solo Pane", #selector(CanvasView.soloFocusedPane(_:)), ""),
        ("Minimize Pane", #selector(CanvasView.minimizeFocusedPane(_:)), "m"),
        ("Close Pane", #selector(CanvasView.closeFocusedPane(_:)), "w"),
        ("Next Pane", #selector(CanvasView.focusNextPane(_:)), "]"),
        ("Previous Pane", #selector(CanvasView.focusPreviousPane(_:)), "["),
    ]))
    return main
}

var debugRun: (Double, URL)?
var showManifestURL: URL?
let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--debug-run"), arguments.count > i + 2, let seconds = Double(arguments[i + 1]) {
    debugRun = (seconds, URL(fileURLWithPath: arguments[i + 2]))
}
var scripted = true
if let i = arguments.firstIndex(of: "--debug-idle"), arguments.count > i + 2, let seconds = Double(arguments[i + 1]) {
    debugRun = (seconds, URL(fileURLWithPath: arguments[i + 2]))
    scripted = false
}
if let i = arguments.firstIndex(of: "--show"), arguments.count > i + 1 {
    showManifestURL = URL(fileURLWithPath: (arguments[i + 1] as NSString).expandingTildeInPath)
}
let app = NSApplication.shared
let delegate = AppDelegate(debugRun: debugRun, showManifestURL: showManifestURL)
delegate.debugScripted = scripted
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = makeMenu()
app.run()

/// Times as `krm history` and the inspector show them: 18:44:31.
enum HistoryFormat {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func time(_ date: Date) -> String {
        formatter.string(from: date)
    }
}
