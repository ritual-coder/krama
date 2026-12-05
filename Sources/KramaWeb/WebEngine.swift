import AppKit
import KramaCommands
import KramaCore
import Metal
import MetalKit
import WebKit

/// Pull-based Metal texture snapshotter for `WebEngine` (`KRAMA_SPEC.md` Phase 8b §5).
@MainActor
public final class WebSnapshotter {
    private let device: MTLDevice
    private lazy var loader = MTKTextureLoader(device: device)

    public init(device: MTLDevice) {
        self.device = device
    }

    public func upload(cgImage: CGImage) -> MTLTexture? {
        try? loader.newTexture(cgImage: cgImage, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
    }

    public func upload(image: NSImage) -> MTLTexture? {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return upload(cgImage: cg)
    }
}

/// Custom `WKWebView` subclass that exposes `Extract Shader…` in the right-click context menu
/// whenever the user has selected text or shader source in the page.
@MainActor
public final class KramaWKWebView: WKWebView {
    weak var ownerPane: WebPaneView?

    override public func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let selected = ownerPane?.lastSelectedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !selected.isEmpty else { return }
        menu.addItem(.separator())
        let item = NSMenuItem(
            title: "Extract Shader…",
            action: #selector(WebPaneView.contextExtractShader(_:)),
            keyEquivalent: ""
        )
        item.target = ownerPane
        menu.addItem(item)
    }

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !WebPaneView.droppedFileURLs(from: sender).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !WebPaneView.droppedFileURLs(from: sender).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override public func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if !WebPaneView.droppedFileURLs(from: sender).isEmpty { return true }
        return super.prepareForDragOperation(sender)
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = WebPaneView.droppedFileURLs(from: sender)
        if !urls.isEmpty {
            return ownerPane?.handleFileDrop(urls, atWindowPoint: sender.draggingLocation) ?? false
        }
        return super.performDragOperation(sender)
    }
}

/// Minimal AppKit + `WKWebView` container for a single `WebNode` pane (Phase 8b §1).
/// Lazy-instantiates WebKit only when mounted/visible, forwards navigation & `target="_blank"`
/// inside Krama, and bridges `window.krama` JS ↔ Krama bus messages.
@MainActor
public final class WebPaneView: NSView, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    public let nodeID: NodeID
    public let nodeName: String

    public private(set) var webView: WKWebView?
    private let headerBar = NSView()
    private let backButton = NSButton(title: "◀", target: nil, action: nil)
    private let forwardButton = NSButton(title: "▶", target: nil, action: nil)
    private let reloadButton = NSButton(title: "↻", target: nil, action: nil)
    private let urlField = NSTextField()

    private let schemeHandler = KramaSchemeHandler()
    private var snapshotter: WebSnapshotter?
    private var popupCountThisSecond: Int = 0
    private var popupWindowStart: TimeInterval = 0

    isolated deinit {
        teardown()
    }

    /// Breaks WebKit retain cycles and stops media/WebGL timers when closing a web pane.
    public func teardown() {
        snapshotter = nil
        if let wv = webView {
            wv.stopLoading()
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "krama")
            wv.configuration.userContentController.removeAllUserScripts()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.removeFromSuperview()
            webView = nil
        }
    }

    public var urlString: String
    public var localFileURL: URL?
    public private(set) var lastSelectedText: String = ""
    public var zoom: Double = 1.0 {
        didSet { webView?.pageZoom = zoom }
    }
    public var isSuspended = false {
        didSet {
            if oldValue != isSuspended { syncSuspension() }
        }
    }
    public var captureEnabled = false {
        didSet {
            if captureEnabled != oldValue {
                if captureEnabled { markSnapshotDirty() }
                syncLiveCaptureTimer()
            }
        }
    }
    public var captureMode: String = "live" {
        didSet { syncLiveCaptureTimer() }
    }
    public var liveFPS: Double = 30.0 {
        didSet { syncLiveCaptureTimer() }
    }

    public var workspaceRootsProvider: () -> [URL] = { [] }
    public var paletteProvider: () -> Theme.Palette = {
        KramaConfig().theme.palette(terminal: KramaConfig().terminal, darkMode: true)
    }

    public var onURLChanged: ((String) -> Void)?
    public var onTitleChanged: ((String) -> Void)?
    public var onOpenSiblingURL: ((String) -> Void)?
    public var onBridgeMessage: ((WebBridgeMessage) -> Void)?
    public var onTextureCaptured: ((MTLTexture) -> Void)?
    public var onFocus: (() -> Void)?
    public var onDropFiles: (([URL], NSPoint) -> Bool)?
    public var onDidFinishLoad: (() -> Void)?

    public static let acceptedFileDragTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        .URL,
        NSPasteboard.PasteboardType("NSFilenamesPboardType"),
    ]

    public static func droppedFileURLs(from info: any NSDraggingInfo) -> [URL] {
        extractFileURLs(from: info.draggingPasteboard)
    }

    /// Reads file URLs across Finder (`NSURL`), drag promises / SwiftUI item providers
    /// (`.fileURL` / `.URL` string items), and legacy `NSFilenamesPboardType` pasteboards.
    public static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let direct = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !direct.isEmpty {
            return direct
        }
        var out: [URL] = []
        var seen = Set<String>()
        func appendIfFile(_ url: URL) {
            guard url.isFileURL else { return }
            let std = url.standardizedFileURL
            if seen.insert(std.path).inserted { out.append(std) }
        }
        for item in pasteboard.pasteboardItems ?? [] {
            for type in [NSPasteboard.PasteboardType.fileURL, .URL] {
                if let raw = item.string(forType: type)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty,
                   let url = URL(string: raw),
                   url.isFileURL {
                    appendIfFile(url)
                }
            }
            if let paths = item.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
                for path in paths where !path.isEmpty {
                    appendIfFile(URL(fileURLWithPath: path))
                }
            }
        }
        if let paths = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            for path in paths where !path.isEmpty {
                appendIfFile(URL(fileURLWithPath: path))
            }
        }
        return out
    }

    private var snapshotInFlight = false
    public private(set) var snapshotDirty = true
    private var liveTimer: Timer?
    private var lastLoadedURL: String?

    public init(nodeID: NodeID, nodeName: String, initialURL: String, localFileURL: URL? = nil, device: MTLDevice) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.urlString = initialURL
        self.localFileURL = localFileURL
        self.snapshotter = WebSnapshotter(device: device)
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes(Self.acceptedFileDragTypes)
        setupHeaderBar()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    @discardableResult
    func handleFileDrop(_ urls: [URL], atWindowPoint point: NSPoint) -> Bool {
        onDropFiles?(urls, point) ?? false
    }

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.droppedFileURLs(from: sender).isEmpty ? [] : .copy
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.droppedFileURLs(from: sender).isEmpty ? [] : .copy
    }

    override public func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !Self.droppedFileURLs(from: sender).isEmpty
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.droppedFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        return handleFileDrop(urls, atWindowPoint: sender.draggingLocation)
    }

    private func setupHeaderBar() {
        headerBar.wantsLayer = true
        addSubview(headerBar)

        for (btn, tip, act) in [
            (backButton, "Back", #selector(goBackPressed)),
            (forwardButton, "Forward", #selector(goForwardPressed)),
            (reloadButton, "Reload page", #selector(reloadPressed)),
        ] as [(NSButton, String, Selector)] {
            btn.isBordered = false
            btn.font = .systemFont(ofSize: 11, weight: .medium)
            btn.toolTip = tip
            btn.target = self
            btn.action = act
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 4
            headerBar.addSubview(btn)
        }

        urlField.isBezeled = false
        urlField.drawsBackground = true
        urlField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        urlField.placeholderString = "https://… or local file"
        urlField.stringValue = urlString
        urlField.target = self
        urlField.action = #selector(urlSubmitted)
        urlField.toolTip = "Enter URL or krama:// address and press Return"
        urlField.wantsLayer = true
        urlField.layer?.cornerRadius = 4
        headerBar.addSubview(urlField)
        applyTheme(paletteProvider())
    }

    public func ensureLoaded() {
        guard !isSuspended else { return }
        if webView == nil {
            let config = WKWebViewConfiguration()
            config.preferences.isElementFullscreenEnabled = true
            let controller = WKUserContentController()
            controller.add(WeakScriptMessageHandler(self), name: "krama")
            let bridgeJS = WKUserScript(
                source: WebBridge.bridgeScript(nodeName: nodeName, palette: paletteProvider()),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            controller.addUserScript(bridgeJS)
            config.userContentController = controller
            schemeHandler.workspaceRootsProvider = workspaceRootsProvider
            schemeHandler.paletteProvider = paletteProvider
            config.setURLSchemeHandler(schemeHandler, forURLScheme: "krama")

            let wv = KramaWKWebView(frame: .zero, configuration: config)
            wv.ownerPane = self
            wv.navigationDelegate = self
            wv.uiDelegate = self
            wv.isInspectable = true
            wv.allowsBackForwardNavigationGestures = true
            wv.pageZoom = zoom
            addSubview(wv)
            self.webView = wv
            needsLayout = true
            loadCurrentURL()
        } else if lastLoadedURL == nil {
            loadCurrentURL()
        }
    }

    public func applyTheme(_ pal: Theme.Palette) {
        headerBar.layer?.backgroundColor = NSColor(srgbRed: pal.panel.r, green: pal.panel.g, blue: pal.panel.b, alpha: 1).cgColor
        let textCol = NSColor(srgbRed: pal.text.r, green: pal.text.g, blue: pal.text.b, alpha: 1)
        let dimCol = NSColor(srgbRed: pal.dim.r, green: pal.dim.g, blue: pal.dim.b, alpha: 1)
        let chassisCol = NSColor(srgbRed: pal.chassis.r, green: pal.chassis.g, blue: pal.chassis.b, alpha: 1)
        let controlCol = NSColor(srgbRed: pal.control.r, green: pal.control.g, blue: pal.control.b, alpha: 1)

        urlField.textColor = textCol
        urlField.backgroundColor = chassisCol
        for btn in [backButton, forwardButton, reloadButton] {
            btn.contentTintColor = dimCol
            btn.layer?.backgroundColor = controlCol.cgColor
        }
        webView?.evaluateJavaScript(WebBridge.themeVariablesScript(from: pal), completionHandler: nil)
    }

    public func navigate(to raw: String) {
        let normalized = Self.normalizeInput(raw)
        urlString = normalized
        urlField.stringValue = normalized
        if normalized.hasPrefix("file://"), let u = URL(string: normalized) {
            localFileURL = u
        } else {
            localFileURL = nil
        }
        onURLChanged?(normalized)
        ensureLoaded()
        loadCurrentURL()
    }

    public func reload() {
        ensureLoaded()
        if let local = localFileURL, local.pathExtension.lowercased() == "json",
           let text = try? String(contentsOf: local, encoding: .utf8) {
            let html = JSONTreeRenderer.htmlDocument(title: local.lastPathComponent, jsonText: text, palette: paletteProvider())
            webView?.loadHTMLString(html, baseURL: KramaSchemeResolver.schemeURL(forLocalFile: local) ?? local.deletingLastPathComponent())
            lastLoadedURL = urlString
            markSnapshotDirty()
            return
        }
        webView?.reload()
        markSnapshotDirty()
    }

    public func reloadWithLiveText(_ text: String) {
        ensureLoaded()
        guard let local = localFileURL else { return }
        let ext = local.pathExtension.lowercased()
        let base = KramaSchemeResolver.schemeURL(forLocalFile: local) ?? local.deletingLastPathComponent()
        if ext == "json" {
            let html = JSONTreeRenderer.htmlDocument(title: local.lastPathComponent, jsonText: text, palette: paletteProvider())
            webView?.loadHTMLString(html, baseURL: base)
        } else if ext == "html" || ext == "htm" {
            webView?.loadHTMLString(text, baseURL: base)
        } else {
            webView?.reload()
        }
        markSnapshotDirty()
    }

    public func goBack() { webView?.goBack() }
    public func goForward() { webView?.goForward() }

    public func evaluateJS(_ script: String, completion: (@Sendable (String?) -> Void)? = nil) {
        ensureLoaded()
        webView?.evaluateJavaScript(script) { result, _ in
            completion?(result.map { String(describing: $0) })
        }
    }

    public func deliverBusValue(address: String, value: JSONValue) {
        guard let webView, !isSuspended, let js = WebBridge.deliverScript(address: address, value: value) else { return }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func deliverParam(_ name: String, value: ParamValue) {
        guard let webView, !isSuspended, let js = WebBridge.paramScript(name: name, value: value) else { return }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func deliverParams(_ values: [String: ParamValue]) {
        guard let webView, !isSuspended, let js = WebBridge.paramsScript(values) else { return }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    public func extractShaderSnippet(completion: @escaping @MainActor @Sendable ((title: String, code: String)?) -> Void) {
        ensureLoaded()
        webView?.evaluateJavaScript(WebBridge.extractShaderJS) { result, _ in
            let parsed: (title: String, code: String)? = {
                guard let dict = result as? [String: Any],
                      let code = dict["code"] as? String,
                      !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                let title = (dict["title"] as? String) ?? "web-shader.fs"
                return (title, code)
            }()
            Task { @MainActor in
                completion(parsed)
            }
        }
    }

    public func restoreScrollPosition(x: Double, y: Double) {
        guard x != 0 || y != 0 else { return }
        webView?.evaluateJavaScript("window.scrollTo(\(x), \(y));", completionHandler: nil)
    }

    public func markSnapshotDirty() {
        snapshotDirty = true
    }

    /// Pull-based capture invoked by `WebNode.render(_:)` only when `captureEnabled` is true.
    public func captureTextureIfNeeded() {
        guard captureEnabled, !isSuspended, let webView, bounds.width > 8, bounds.height > 8 else { return }
        if captureMode != "live" && !snapshotDirty { return }
        guard !snapshotInFlight else { return }
        snapshotDirty = false
        snapshotInFlight = true
        let conf = WKSnapshotConfiguration()
        conf.rect = webView.bounds
        webView.takeSnapshot(with: conf) { [weak self] image, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshotInFlight = false
                guard let image, let tex = self.snapshotter?.upload(image: image) else { return }
                self.onTextureCaptured?(tex)
            }
        }
    }

    public func place(in rect: NSRect) {
        let changed = frame != rect
        frame = rect
        if !isHidden && !isSuspended {
            ensureLoaded()
        }
        if changed { markSnapshotDirty() }
    }

    override public func layout() {
        super.layout()
        let barH: CGFloat = 28
        headerBar.frame = NSRect(x: 0, y: max(0, bounds.height - barH), width: bounds.width, height: barH)
        let pad: CGFloat = 5
        let btnH: CGFloat = 20
        let btnY = (barH - btnH) / 2
        backButton.frame = NSRect(x: pad, y: btnY, width: 22, height: btnH)
        forwardButton.frame = NSRect(x: backButton.frame.maxX + 3, y: btnY, width: 22, height: btnH)
        reloadButton.frame = NSRect(x: forwardButton.frame.maxX + 3, y: btnY, width: 22, height: btnH)

        let urlX = reloadButton.frame.maxX + 6
        let urlW = max(40, bounds.width - urlX - pad)
        urlField.frame = NSRect(x: urlX, y: btnY, width: urlW, height: btnH)

        webView?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - barH))
        backButton.isEnabled = webView?.canGoBack == true
        forwardButton.isEnabled = webView?.canGoForward == true
    }

    override public func mouseDown(with event: NSEvent) {
        onFocus?()
        super.mouseDown(with: event)
    }

    private func loadCurrentURL() {
        guard let webView else { return }
        if let local = localFileURL, local.pathExtension.lowercased() == "json",
           let text = try? String(contentsOf: local, encoding: .utf8) {
            let html = JSONTreeRenderer.htmlDocument(title: local.lastPathComponent, jsonText: text, palette: paletteProvider())
            webView.loadHTMLString(html, baseURL: KramaSchemeResolver.schemeURL(forLocalFile: local) ?? local.deletingLastPathComponent())
            lastLoadedURL = urlString
            return
        }
        guard let url = URL(string: urlString) else { return }
        if url.isFileURL {
            // Serve local HTML/WebGL over `krama://file/...` so ES modules, importmaps, and fetch() avoid `file://` CORS blocks.
            if let schemeURL = KramaSchemeResolver.schemeURL(forLocalFile: url) {
                webView.load(URLRequest(url: schemeURL))
            } else {
                webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            }
        } else {
            webView.load(URLRequest(url: url))
        }
        lastLoadedURL = urlString
    }

    private func syncSuspension() {
        if isSuspended {
            liveTimer?.invalidate()
            liveTimer = nil
        } else {
            ensureLoaded()
            syncLiveCaptureTimer()
        }
    }

    private func syncLiveCaptureTimer() {
        liveTimer?.invalidate()
        liveTimer = nil
        guard captureEnabled, !isSuspended, captureMode == "live" else { return }
        let interval = 1.0 / min(max(liveFPS, 5.0), 60.0)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureTextureIfNeeded()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    // MARK: Actions

    @objc private func goBackPressed() { onFocus?(); goBack() }
    @objc private func goForwardPressed() { onFocus?(); goForward() }
    @objc private func reloadPressed() { onFocus?(); reload() }

    @objc private func urlSubmitted() {
        onFocus?()
        navigate(to: urlField.stringValue)
    }

    @objc func contextExtractShader(_ sender: Any?) {
        onFocus?()
        let selected = lastSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageTitle = (webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? "web-shader"
        let cleanTitle = pageTitle.replacingOccurrences(of: "[^a-zA-Z0-9._-]+", with: "_", options: .regularExpression) + ".fs"
        if !selected.isEmpty {
            onBridgeMessage?(.sendShader(code: selected, title: cleanTitle))
            return
        }
        extractShaderSnippet { [weak self] extracted in
            guard let self, let extracted else { return }
            self.onBridgeMessage?(.sendShader(code: extracted.code, title: extracted.title))
        }
    }

    /// Captures one preview texture even when texture ports are unwired (used on navigation/Patchbay refresh).
    public func captureThumbnailSnapshot() {
        guard !isSuspended, let webView, webView.bounds.width > 8, webView.bounds.height > 8 else { return }
        guard !snapshotInFlight else { return }
        snapshotInFlight = true
        let conf = WKSnapshotConfiguration()
        conf.rect = webView.bounds
        webView.takeSnapshot(with: conf) { [weak self] image, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshotInFlight = false
                guard let image, let tex = self.snapshotter?.upload(image: image) else { return }
                self.onTextureCaptured?(tex)
            }
        }
    }

    // MARK: WKNavigationDelegate & WKUIDelegate & WKScriptMessageHandler

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let rawURL = webView.url, rawURL.absoluteString != "about:blank" {
            let displayURL: String
            if let local = KramaSchemeResolver.localFileURL(fromSchemeURL: rawURL) {
                localFileURL = local
                displayURL = local.absoluteString
            } else {
                displayURL = rawURL.absoluteString
            }
            urlString = displayURL
            urlField.stringValue = displayURL
            onURLChanged?(displayURL)
        }
        if let title = webView.title, !title.isEmpty {
            onTitleChanged?(title)
        }
        applyTheme(paletteProvider())
        backButton.isEnabled = webView.canGoBack
        forwardButton.isEnabled = webView.canGoForward
        onDidFinishLoad?()
        markSnapshotDirty()
        captureThumbnailSnapshot()
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .other else {
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - popupWindowStart > 2.0 {
            popupWindowStart = now
            popupCountThisSecond = 0
        }
        guard popupCountThisSecond < 3 else { return nil }
        popupCountThisSecond += 1
        if let targetURL = navigationAction.request.url?.absoluteString {
            onOpenSiblingURL?(targetURL)
        }
        return nil
    }

    /// Only trusted local/internal origins (`krama://` and `file://`) may trigger shader save prompts.
    public nonisolated static func allowsSendShader(originProtocol: String) -> Bool {
        let scheme = originProtocol.lowercased()
        return scheme == "krama" || scheme == "file"
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.name == "krama",
              let parsed = WebBridgeMessage.parse(message.body) else { return }
        if case .sendShader = parsed {
            guard Self.allowsSendShader(originProtocol: message.frameInfo.securityOrigin.protocol) else { return }
        }
        if case .selection(let text) = parsed {
            lastSelectedText = text
            return
        }
        if case .dirtySnapshot = parsed {
            markSnapshotDirty()
            return
        }
        onBridgeMessage?(parsed)
    }

    // MARK: Helpers

    public static func normalizeInput(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "krama://welcome" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("krama://") || trimmed.hasPrefix("file://") {
            return trimmed
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") || FileManager.default.fileExists(atPath: expanded) {
            return URL(fileURLWithPath: expanded).absoluteString
        }
        if trimmed.contains(".") && !trimmed.contains(" ") {
            return "https://\(trimmed)"
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        return "https://duckduckgo.com/?q=\(encoded)"
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
