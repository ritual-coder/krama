import AppKit
import Foundation
import KramaCommands
import KramaCore
import KramaWeb
import Metal

/// Live interactive WebKit browser, WebGL canvas, HTML/CSS/JS GUI, or JSON tree pane
/// (`KRAMA_SPEC.md` Phase 8b). Captures GPU `MTLTexture` output lazily only when `texture` is wired.
@MainActor
public final class WebNode: CanvasNode, StatusBadgeProviding, DefaultValueProviding {
    public static let supportedFileExtensions: Set<String> = ["html", "htm", "json"]
    public static let reservedParams: Set<String> = ["url", "zoom", "capture_mode", "live_fps", "scroll_x", "scroll_y"]

    public let id: NodeID
    public let name: String
    public let paneView: WebPaneView
    public private(set) var outputTexture: MTLTexture?
    public private(set) var urlString: String
    public private(set) var fileURL: URL?

    public private(set) var subscribedPatterns: Set<String> = []
    public private(set) var emittedSignals: [String: Double] = [:]
    private var dynamicSpecs: [ParamSpec] = []
    private var dynamicDefaults: [String: ParamValue] = [:]
    private var dynamicValues: [String: ParamValue] = [:]

    public var captureMode: String = "live" {
        didSet { paneView.captureMode = captureMode }
    }
    public var liveFPS: Double = 30.0 {
        didSet { paneView.liveFPS = liveFPS }
    }
    public var zoom: Double = 1.0 {
        didSet { paneView.zoom = zoom }
    }
    public private(set) var scrollX: Double = 0
    public private(set) var scrollY: Double = 0
    public private(set) var textureCaptureEnabled = false
    public var needsRender: Bool { textureCaptureEnabled && (captureMode == "live" || paneView.snapshotDirty) }

    public var onSignalEmitted: ((String, Double) -> Void)?
    public var onDataEmitted: ((String, JSONValue) -> Void)?
    public var onShaderExtracted: ((String, String) -> Void)?
    public var onOpenPopup: ((String) -> Void)?
    public var onURLChanged: ((String) -> Void)?
    public var onTextureUpdated: (() -> Void)?
    public var onFocus: (() -> Void)?
    public var onParamsChanged: (() -> Void)?
    public var onDropFiles: (([URL], NSPoint) -> Bool)? {
        get { paneView.onDropFiles }
        set { paneView.onDropFiles = newValue }
    }

    public var statusBadge: String? {
        if paneView.isSuspended { return "IDLE" }
        if textureCaptureEnabled { return captureMode == "live" ? "WEBGL LIVE" : "HUD TEX" }
        return !emittedSignals.isEmpty ? "BRIDGE" : nil
    }

    public init(id: NodeID, name: String, target: String, context: RenderContext,
                workspaceRootsProvider: @escaping () -> [URL] = { [] },
                paletteProvider: @escaping () -> Theme.Palette = { KramaConfig().theme.palette(terminal: KramaConfig().terminal, darkMode: true) }) {
        self.id = id
        self.name = name
        let normalized = WebPaneView.normalizeInput(target)
        self.urlString = normalized
        if normalized.hasPrefix("file://"), let u = URL(string: normalized) {
            self.fileURL = u
        } else if let direct = Self.resolveLocalURL(target) {
            self.fileURL = direct
            self.urlString = direct.absoluteString
        }
        self.paneView = WebPaneView(nodeID: id, nodeName: name, initialURL: self.urlString, localFileURL: self.fileURL, device: context.device)
        self.paneView.workspaceRootsProvider = workspaceRootsProvider
        self.paneView.paletteProvider = paletteProvider
        reloadDynamicParamsFromDisk()
        wirePaneView()
    }

    private static func resolveLocalURL(_ raw: String) -> URL? {
        let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") || FileManager.default.fileExists(atPath: expanded) else { return nil }
        return URL(fileURLWithPath: expanded)
    }

    private func wirePaneView() {
        paneView.onURLChanged = { [weak self] nextURL in
            guard let self else { return }
            self.urlString = nextURL
            if nextURL.hasPrefix("file://"), let u = URL(string: nextURL) {
                self.fileURL = u
            } else {
                self.fileURL = nil
            }
            self.reloadDynamicParamsFromDisk()
            self.onURLChanged?(nextURL)
        }
        paneView.onDidFinishLoad = { [weak self] in
            guard let self else { return }
            let merged = self.resolvedDynamicParams()
            if !merged.isEmpty {
                self.paneView.deliverParams(merged)
            }
        }
        paneView.onOpenSiblingURL = { [weak self] url in
            self?.onOpenPopup?(url)
        }
        paneView.onTextureCaptured = { [weak self] tex in
            self?.outputTexture = tex
            self?.onTextureUpdated?()
        }
        paneView.onFocus = { [weak self] in
            self?.onFocus?()
        }
        paneView.onBridgeMessage = { [weak self] msg in
            guard let self else { return }
            switch msg {
            case .signal(let channel, let value):
                if self.emittedSignals[channel] != nil || self.emittedSignals.count < 256 {
                    self.emittedSignals[channel] = value
                }
                self.onSignalEmitted?(channel, value)
            case .data(let channel, let payload):
                self.onDataEmitted?(channel, payload)
            case .subscribe(let pattern):
                if self.subscribedPatterns.count < 256 {
                    self.subscribedPatterns.insert(pattern)
                }
            case .sendShader(let code, let title):
                self.onShaderExtracted?(title, code)
            case .dirtySnapshot, .selection:
                self.paneView.markSnapshotDirty()
            }
        }
    }

    // MARK: CanvasNode & Controls

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("url", .text, "URL, local file path, or krama:// address", group: "Web"),
            ParamSpec("zoom", .number(0.5...2.5), "Page zoom factor", group: "Web", step: 0.05),
            ParamSpec("capture_mode", .choice(["live", "snapshot"]), "Continuous WebGL capture when wired vs pull-based HUD snapshot", group: "Web"),
            ParamSpec("live_fps", .number(5...60), "Frame rate cap for live WebGL texture capture", group: "Web", step: 1),
            ParamSpec("scroll_x", .number(0...50000), "Horizontal scroll offset in CSS pixels", group: "Web", step: 1),
            ParamSpec("scroll_y", .number(0...50000), "Vertical scroll offset in CSS pixels", group: "Web", step: 1),
        ] + dynamicSpecs
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("url", .string(let s)):
            navigate(to: s)
        case ("zoom", .float(let v)):
            zoom = min(max(v, 0.5), 2.5)
        case ("capture_mode", .string(let s)):
            captureMode = (s == "snapshot") ? "snapshot" : "live"
        case ("live_fps", .float(let v)):
            liveFPS = min(max(v, 5), 60)
        case ("scroll_x", .float(let v)):
            scrollX = max(0, v)
            paneView.restoreScrollPosition(x: scrollX, y: scrollY)
        case ("scroll_y", .float(let v)):
            scrollY = max(0, v)
            paneView.restoreScrollPosition(x: scrollX, y: scrollY)
        default:
            if let spec = dynamicSpecs.first(where: { $0.name == name }), spec.fits(value) {
                dynamicValues[name] = value
                paneView.deliverParam(name, value: value)
            }
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "url": return .string(urlString)
        case "zoom": return .float(zoom)
        case "capture_mode": return .string(captureMode)
        case "live_fps": return .float(liveFPS)
        case "scroll_x": return .float(scrollX)
        case "scroll_y": return .float(scrollY)
        default: return dynamicValues[name] ?? dynamicDefaults[name]
        }
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        switch name {
        case "zoom": return .float(1.0)
        case "capture_mode": return .string("live")
        case "live_fps": return .float(30.0)
        case "scroll_x", "scroll_y": return .float(0.0)
        default: return dynamicDefaults[name]
        }
    }

    public func reloadDynamicParamsFromDisk() {
        guard let url = fileURL,
              ["html", "htm", "js", "mjs"].contains(url.pathExtension.lowercased()),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            clearDynamicParamsIfNeeded()
            return
        }
        reloadDynamicParams(fromText: text)
    }

    public func reloadDynamicParams(fromText text: String) {
        let reserved = Self.reservedParams.union(Set(ParamSpec.drawing.map(\.name))).union(Set(ParamSpec.framing.map(\.name)))
        guard let header = try? ISFHeader.readEmbedded(text, reserved: reserved, group: "Web Params") else {
            return
        }
        let nextSpecs = header.node.settings
        let nextDefaults = header.node.defaults
        var nextValues: [String: ParamValue] = [:]
        for spec in nextSpecs {
            if let existing = dynamicValues[spec.name], spec.fits(existing) {
                nextValues[spec.name] = existing
            } else if let def = nextDefaults[spec.name] {
                nextValues[spec.name] = def
            }
        }
        let changed = nextSpecs != dynamicSpecs || nextDefaults != dynamicDefaults
        dynamicSpecs = nextSpecs
        dynamicDefaults = nextDefaults
        dynamicValues = nextValues
        let resolved = resolvedDynamicParams()
        if !resolved.isEmpty { paneView.deliverParams(resolved) }
        if changed { onParamsChanged?() }
    }

    private func clearDynamicParamsIfNeeded() {
        guard !dynamicSpecs.isEmpty || !dynamicDefaults.isEmpty else { return }
        dynamicSpecs = []
        dynamicDefaults = [:]
        dynamicValues = [:]
        onParamsChanged?()
    }

    private func resolvedDynamicParams() -> [String: ParamValue] {
        var out = dynamicDefaults
        for (k, v) in dynamicValues { out[k] = v }
        return out
    }

    public func setTextureCaptureEnabled(_ enabled: Bool) {
        textureCaptureEnabled = enabled
        paneView.captureEnabled = enabled
        if !enabled {
            outputTexture = nil
        } else {
            paneView.ensureLoaded()
            paneView.markSnapshotDirty()
        }
    }

    public func setSuspended(_ suspended: Bool) {
        paneView.isSuspended = suspended
    }

    public func navigate(to raw: String) {
        urlString = WebPaneView.normalizeInput(raw)
        if urlString.hasPrefix("file://"), let u = URL(string: urlString) {
            fileURL = u
        } else {
            fileURL = nil
        }
        reloadDynamicParamsFromDisk()
        paneView.navigate(to: urlString)
    }

    public func reload() {
        reloadDynamicParamsFromDisk()
        paneView.reload()
    }

    public func reloadWithLiveText(_ text: String) {
        reloadDynamicParams(fromText: text)
        paneView.reloadWithLiveText(text)
    }
    public func goBack() { paneView.goBack() }
    public func goForward() { paneView.goForward() }
    public func applyTheme(_ palette: Theme.Palette) { paneView.applyTheme(palette) }

    public func injectSignal(_ channel: String, value: Double) {
        emittedSignals[channel] = value
        onSignalEmitted?(channel, value)
    }

    public func deliverBusIfSubscribed(address: String, value: JSONValue) {
        guard !subscribedPatterns.isEmpty, !paneView.isSuspended else { return }
        let matched = subscribedPatterns.contains { pat in
            if pat == "*" || pat == address { return true }
            if pat.hasSuffix("*") {
                return address.hasPrefix(String(pat.dropLast()))
            }
            return false
        }
        guard matched else { return }
        paneView.deliverBusValue(address: address, value: value)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard textureCaptureEnabled else { return }
        paneView.captureTextureIfNeeded()
    }

    /// Starter Three.js WebGL HTML template with ISF-style Inspector parameters (`window.krama.params`)
    /// and Krama bus hooks (`window.krama.subscribe('/audio/*', ...)`).
    public static func starterThreeJSHTML(name: String) -> String {
        let title = name.isEmpty ? "threejs-sketch" : name
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <title>\(title)</title>
        <!--
        /*{
          "DESCRIPTION": "Three.js WebGL scene for Krama with Inspector + Control Surface parameters",
          "INPUTS": [
            { "NAME": "speed", "LABEL": "Spin Speed", "TYPE": "float", "DEFAULT": 1.0, "MIN": 0.0, "MAX": 4.0 },
            { "NAME": "twist", "LABEL": "Twist", "TYPE": "float", "DEFAULT": 0.35, "MIN": 0.0, "MAX": 2.0 },
            { "NAME": "wireframe", "LABEL": "Wireframe", "TYPE": "bool", "DEFAULT": 0 },
            { "NAME": "color", "LABEL": "Color", "TYPE": "color", "DEFAULT": [0.3, 0.7, 1.0, 1.0] }
          ]
        }*/
        -->
        <style>
          html, body { margin: 0; width: 100%; height: 100%; overflow: hidden; background: var(--krama-chassis, #11151c); }
          canvas { display: block; width: 100%; height: 100%; }
          #fallback { position: fixed; inset: 0; display: none; place-items: center; color: var(--krama-dim, #9aa4b2); font: 12px/1.5 ui-monospace, monospace; padding: 24px; text-align: center; }
        </style>
        <script type="importmap">
        {
          "imports": {
            "three": "https://cdn.jsdelivr.net/npm/three@0.170.0/build/three.module.js"
          }
        }
        </script>
        </head>
        <body>
        <div id="fallback">Three.js CDN could not be loaded (check internet connection or point importmap to a local three.module.js).</div>
        <script type="module">
        import * as THREE from 'three';

        const state = { speed: 1.0, twist: 0.35, wireframe: false, color: '#4db3ff', audio: 0.0 };
        if (window.krama) {
          Object.assign(state, window.krama.params || {});
          window.krama.onParam('*', (name, val) => { state[name] = val; applyParams(); });
          window.krama.subscribe('/audio/*', (val) => { state.audio = Number(val) || 0; });
        }

        const renderer = new THREE.WebGLRenderer({ antialias: true, preserveDrawingBuffer: true });
        renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
        renderer.setSize(window.innerWidth, window.innerHeight);
        document.body.appendChild(renderer.domElement);

        const scene = new THREE.Scene();
        const camera = new THREE.PerspectiveCamera(45, window.innerWidth / window.innerHeight, 0.1, 100);
        camera.position.set(0, 0.4, 3.6);

        function parseHexRGBA(hex) {
          const h = String(hex || '#FFFFFF').replace(/^#/, '');
          const rgb = '#' + h.slice(0, 6);
          const alpha = h.length === 8 ? parseInt(h.slice(6, 8), 16) / 255 : 1;
          return { rgb, alpha: Number.isFinite(alpha) ? alpha : 1 };
        }
        const initCol = parseHexRGBA(state.color);
        const geo = new THREE.TorusKnotGeometry(0.85, 0.28, 160, 28);
        const mat = new THREE.MeshStandardMaterial({
          color: new THREE.Color(initCol.rgb),
          opacity: initCol.alpha,
          transparent: initCol.alpha < 1,
          metalness: 0.35,
          roughness: 0.25
        });
        const mesh = new THREE.Mesh(geo, mat);
        scene.add(mesh);

        const keyLight = new THREE.DirectionalLight(0xffffff, 2.2);
        keyLight.position.set(2, 3, 4);
        scene.add(keyLight, new THREE.AmbientLight(0x405070, 0.9));

        function applyParams() {
          mat.wireframe = Boolean(state.wireframe);
          if (state.color) {
            const c = parseHexRGBA(state.color);
            mat.color.set(c.rgb);
            mat.opacity = c.alpha;
            mat.transparent = c.alpha < 1;
          }
        }
        applyParams();

        window.addEventListener('resize', () => {
          camera.aspect = window.innerWidth / window.innerHeight;
          camera.updateProjectionMatrix();
          renderer.setSize(window.innerWidth, window.innerHeight);
        });

        const clock = new THREE.Clock();
        renderer.setAnimationLoop(() => {
          const dt = clock.getDelta();
          const t = clock.elapsedTime;
          mesh.rotation.y += dt * (Number(state.speed) || 0) * 0.9;
          mesh.rotation.x += dt * (Number(state.speed) || 0) * 0.45;
          const s = 1.0 + Math.sin(t * 2.0) * (Number(state.twist) || 0) * 0.15 + state.audio * 0.25;
          mesh.scale.setScalar(s);
          renderer.render(scene, camera);
        });
        </script>
        </body>
        </html>
        """
    }
}
