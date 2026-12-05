import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import KramaCore
import Metal
import QuartzCore

/// Description of a physical display connected to this Mac (`OutputNode` targets).
public struct DisplayInfo: Sendable, Codable, Equatable {
    public let index: Int
    public let screenID: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let scale: Double
    public let isMain: Bool

    public var choiceLabel: String {
        "\(index): \(name) (\(width)x\(height))"
    }
}

@MainActor
private final class OutputMetalView: NSView {
    let metalLayer = CAMetalLayer()

    init(frame: NSRect, device: MTLDevice) {
        super.init(frame: frame)
        metalLayer.device = device
        metalLayer.pixelFormat = RenderContext.pixelFormat
        metalLayer.framebufferOnly = true
        // Main CanvasView's CAMetalDisplayLink already paces frames at vsync; keeping displaySyncEnabled off
        // prevents nextDrawable() on this secondary window from blocking the main thread / starving Output.
        metalLayer.displaySyncEnabled = false
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
}

/// Drives an external fullscreen display or independent monitor window from any wired `"in"`
/// texture in the same Metal command buffer (`KRAMA_SPEC.md` Phase 6 step 1).
@MainActor
public final class OutputNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private let compositor: Compositor?
    private let headless: Bool
    private var inputs: [String: MTLTexture] = [:]
    private var dirty = true

    private var displayChoice: String
    private var fullscreen: Bool
    private var fitMode = "fit"
    private var blackout = false
    private var testPattern = false
    private var enabled = true

    private var window: NSWindow?
    private var outputView: OutputMetalView?
    private var blackTexture: MTLTexture?
    private var patternTexture: MTLTexture?
    private var screenObserver: NSObjectProtocol?
    private var closeDelegate: OutputWindowCloseDelegate?

    /// Invoked on the main actor when the user closes the Output window via its close button.
    public var onWindowClosed: (() -> Void)?

    public static func listDisplays() -> [DisplayInfo] {
        NSScreen.screens.enumerated().map { idx, screen in
            let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? UInt32(idx + 1)
            let scale = Double(screen.backingScaleFactor)
            let w = Int((screen.frame.width * screen.backingScaleFactor).rounded())
            let h = Int((screen.frame.height * screen.backingScaleFactor).rounded())
            return DisplayInfo(
                index: idx + 1,
                screenID: num,
                name: screen.localizedName,
                width: max(1, w),
                height: max(1, h),
                scale: scale,
                isMain: screen == NSScreen.main
            )
        }
    }

    public var paramSpecs: [ParamSpec] {
        let displays = ["window"] + Self.listDisplays().map(\.choiceLabel)
        let choices = displays.contains(displayChoice) ? displays : [displayChoice] + displays
        return [
            ParamSpec("display", .choice(choices), "target external display or floating window", group: "Output"),
            ParamSpec("fullscreen", .bool, "fill the selected display without window chrome", group: "Output"),
            ParamSpec("output_fit", .choice(["fit", "fill", "stretch", "actual"]), "how the picture scales onto the output display", group: "Output"),
            ParamSpec("blackout", .bool, "cut output immediately to black", group: "Output"),
            ParamSpec("test_pattern", .bool, "show SMPTE-style color bars & alignment grid", group: "Output"),
            ParamSpec("enabled", .bool, "open or close the external output window", group: "Output"),
        ]
    }

    public var needsRender: Bool {
        dirty || enabled
    }

    public init(id: NodeID, target: String = "", context: RenderContext, headless: Bool = false) {
        self.id = id
        self.context = context
        self.headless = headless
        self.compositor = try? Compositor(context: context)

        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let displays = Self.listDisplays()
        if trimmed.isEmpty || trimmed.lowercased() == "window" {
            self.displayChoice = "window"
            self.fullscreen = false
        } else if let matched = Self.resolveDisplay(trimmed, in: displays) {
            self.displayChoice = matched.choiceLabel
            self.fullscreen = true
        } else {
            // Default to external secondary display if present, otherwise window monitor.
            if let secondary = displays.first(where: { !$0.isMain }) ?? displays.dropFirst().first {
                self.displayChoice = secondary.choiceLabel
                self.fullscreen = true
            } else {
                self.displayChoice = "window"
                self.fullscreen = false
            }
        }

        if !headless {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.syncWindow() }
            }
            syncWindow()
        }
    }

    func handleWindowClosed() {
        enabled = false
        dirty = true
        statusBadge = "output paused"
        onWindowClosed?()
    }

    public func stop() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        closeDelegate?.ignoreNextClose = true
        window?.orderOut(nil)
        window?.close()
        window = nil
        outputView = nil
        closeDelegate = nil
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        if textures["in"] !== inputs["in"] {
            inputs = textures
            dirty = true
        } else if textures["in"] != nil {
            inputs = textures
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("display", .string(let s)):
            let displays = Self.listDisplays()
            if s.lowercased() == "window" {
                displayChoice = "window"
                fullscreen = false
            } else if let matched = Self.resolveDisplay(s, in: displays) {
                displayChoice = matched.choiceLabel
                fullscreen = true
            } else {
                displayChoice = s
            }
            dirty = true
            syncWindow()
        case ("fullscreen", .bool(let b)):
            fullscreen = b
            dirty = true
            syncWindow()
        case ("output_fit", .string(let s)), ("fit", .string(let s)):
            fitMode = s
            dirty = true
        case ("blackout", .bool(let b)):
            blackout = b
            dirty = true
        case ("test_pattern", .bool(let b)):
            testPattern = b
            dirty = true
        case ("enabled", .bool(let b)):
            enabled = b
            dirty = true
            syncWindow()
        default:
            break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "display": return .string(displayChoice)
        case "fullscreen": return .bool(fullscreen)
        case "output_fit", "fit": return .string(fitMode)
        case "blackout": return .bool(blackout)
        case "test_pattern": return .bool(testPattern)
        case "enabled": return .bool(enabled)
        default: return nil
        }
    }

    public static func resolveDisplay(_ query: String, in displays: [DisplayInfo]) -> DisplayInfo? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        if let exact = displays.first(where: { $0.choiceLabel.lowercased() == q }) { return exact }
        if let idx = Int(q), let byIndex = displays.first(where: { $0.index == idx }) { return byIndex }
        if q.hasPrefix("display "), let num = Int(q.dropFirst(8)), let byNum = displays.first(where: { $0.index == num }) {
            return byNum
        }
        return displays.first(where: { $0.name.lowercased().contains(q) })
    }

    private func targetScreen() -> NSScreen? {
        guard displayChoice != "window" else { return nil }
        let displays = Self.listDisplays()
        guard let info = Self.resolveDisplay(displayChoice, in: displays) else { return nil }
        let idx = info.index - 1
        return NSScreen.screens.indices.contains(idx) ? NSScreen.screens[idx] : nil
    }

    private func syncWindow() {
        guard !headless, NSApp != nil else { return }
        guard enabled else {
            window?.orderOut(nil)
            statusBadge = "output paused"
            return
        }

        let targetScreen = self.targetScreen()
        if displayChoice != "window", targetScreen == nil {
            statusBadge = "display disconnected — window mode"
        }

        let screen = targetScreen ?? NSScreen.main ?? NSScreen.screens.first
        let desiredRect: NSRect
        let wantsBorderless = (fullscreen && targetScreen != nil)
        if wantsBorderless, let screen {
            desiredRect = screen.frame
        } else if let screen {
            let vf = screen.visibleFrame
            let w = min(960, vf.width * 0.72)
            let h = min(540, vf.height * 0.72)
            desiredRect = NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
        } else {
            desiredRect = NSRect(x: 100, y: 100, width: 800, height: 450)
        }

        let desiredStyle: NSWindow.StyleMask = wantsBorderless ? [.borderless] : [.titled, .closable, .resizable, .miniaturizable]
        if window == nil || window?.styleMask != desiredStyle {
            closeDelegate?.ignoreNextClose = true
            window?.orderOut(nil)
            window?.close()
            let win = NSWindow(contentRect: desiredRect, styleMask: desiredStyle, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.backgroundColor = .black
            win.title = displayChoice == "window" ? "Krama Output" : "Krama Output — \(displayChoice)"
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.level = wantsBorderless ? .floating : .normal
            let delegate = OutputWindowCloseDelegate { [weak self] in
                self?.handleWindowClosed()
            }
            win.delegate = delegate
            self.closeDelegate = delegate
            let metalView = OutputMetalView(frame: NSRect(origin: .zero, size: desiredRect.size), device: context.device)
            win.contentView = metalView
            self.window = win
            self.outputView = metalView
        } else if let win = window {
            win.level = wantsBorderless ? .floating : .normal
            if wantsBorderless {
                win.setFrame(desiredRect, display: true)
            }
        }
        if wantsBorderless {
            window?.orderFront(nil)
        } else {
            window?.makeKeyAndOrderFront(nil)
        }
    }

    private func ensureBlackTexture() -> MTLTexture? {
        if let blackTexture { return blackTexture }
        let tex = try? context.makeTarget(width: 2, height: 2)
        if let tex {
            var bytes = [UInt8](repeating: 0, count: 16)
            for i in stride(from: 3, to: 16, by: 4) { bytes[i] = 255 }
            tex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: bytes, bytesPerRow: 8)
            blackTexture = tex
        }
        return tex
    }

    private func ensureTestPatternTexture() -> MTLTexture? {
        if let patternTexture { return patternTexture }
        let w = 1280, h = 720
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info),
              let pixels = ctx.data else { return nil }
        let bars: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), (0.75, 0.75, 0.0), (0.0, 0.75, 0.75), (0.0, 0.75, 0.0),
            (0.75, 0.0, 0.75), (0.75, 0.0, 0.0), (0.0, 0.0, 0.75)
        ]
        let barW = CGFloat(w) / CGFloat(bars.count)
        for (i, rgb) in bars.enumerated() {
            ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            ctx.fill(CGRect(x: CGFloat(i) * barW, y: CGFloat(h) * 0.25, width: barW + 1, height: CGFloat(h) * 0.75))
        }
        ctx.setFillColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h) * 0.25))
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.45)
        ctx.setLineWidth(2)
        ctx.stroke(CGRect(x: 2, y: 2, width: CGFloat(w - 4), height: CGFloat(h - 4)))
        ctx.strokeEllipse(in: CGRect(x: CGFloat(w) / 2 - 140, y: CGFloat(h) / 2 - 140, width: 280, height: 280))
        guard let tex = try? context.makeTarget(width: w, height: h) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
        patternTexture = tex
        return tex
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let activeTex: MTLTexture?
        if blackout {
            activeTex = ensureBlackTexture()
            statusBadge = "blackout"
        } else if testPattern {
            activeTex = ensureTestPatternTexture()
            statusBadge = enabled ? "test pattern" : "output paused"
        } else if let src = inputs["in"] {
            activeTex = src
            if displayChoice == "window" || targetScreen() != nil {
                statusBadge = enabled ? nil : "output paused"
            }
        } else {
            activeTex = nil
            statusBadge = enabled ? "no input connected" : "output paused"
        }

        if let activeTex {
            if outputTexture == nil || outputTexture?.width != activeTex.width || outputTexture?.height != activeTex.height {
                outputTexture = try? context.makeTarget(width: activeTex.width, height: activeTex.height)
            }
            if let dst = outputTexture {
                context.copyTexture(activeTex, into: dst, flipY: false, on: commandBuffer)
            }
        } else {
            outputTexture = nil
        }

        guard enabled, !headless, let compositor, let metalView = outputView,
              window?.isVisible == true,
              window?.occlusionState.contains(.visible) == true,
              let drawable = metalView.metalLayer.nextDrawable() else { return }
        let dw = CGFloat(drawable.texture.width), dh = CGFloat(drawable.texture.height)
        if let tex = activeTex {
            let sw = CGFloat(tex.width), sh = CGFloat(tex.height)
            let scale: CGFloat
            switch fitMode {
            case "fill": scale = max(dw / sw, dh / sh)
            case "actual": scale = 1
            case "stretch": scale = 0
            default: scale = min(dw / sw, dh / sh)
            }
            let rw = scale == 0 ? 1.0 : (sw * scale) / dw
            let rh = scale == 0 ? 1.0 : (sh * scale) / dh
            let placement = Placement(
                texture: tex,
                rect: CGRect(x: (1.0 - rw) / 2.0, y: (1.0 - rh) / 2.0, width: rw, height: rh)
            )
            compositor.draw([placement], into: drawable.texture, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1), commandBuffer: commandBuffer)
        } else {
            compositor.draw([], into: drawable.texture, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1), commandBuffer: commandBuffer)
        }
        commandBuffer.present(drawable)
    }
}

@MainActor
private final class OutputWindowCloseDelegate: NSObject, NSWindowDelegate {
    var ignoreNextClose = false
    let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        if ignoreNextClose {
            ignoreNextClose = false
            return
        }
        onClose()
    }
}
