import AppKit
import Foundation
import KramaCode
import KramaCommands
import KramaCore
import KramaRender
import KramaWeb
import Testing

@Test func jsonTreeRendererParsesAndRendersThemedHTML() throws {
    let sample = """
    {
      "studio": "krama",
      "bpm": 128,
      "live": true,
      "tags": ["shader", "webgl"],
      "empty": null
    }
    """
    let tree = try JSONTreeRenderer.parse(text: sample)
    #expect(tree.kind == .object)
    #expect(tree.children.count == 5)
    #expect(tree.children.first(where: { $0.key == "bpm" })?.summary == "128")
    #expect(tree.children.first(where: { $0.key == "tags" })?.kind == .array)

    let html = JSONTreeRenderer.htmlDocument(title: "test.json", jsonText: sample)
    #expect(html.contains("--krama-surface"))
    #expect(html.contains("krama"))
    #expect(html.contains("<details"))

    let malformedHTML = JSONTreeRenderer.htmlDocument(title: "bad.json", jsonText: "{bad json")
    #expect(malformedHTML.contains("Invalid JSON"))
}

@Test func kramaSchemeResolvesFilesJSONAndBlocksTraversal() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-web-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let htmlURL = dir.appendingPathComponent("hud.html")
    try "<html><body>Hello Krama</body></html>".write(to: htmlURL, atomically: true, encoding: .utf8)
    let jsonURL = dir.appendingPathComponent("state.json")
    try "{\"intensity\":0.75}".write(to: jsonURL, atomically: true, encoding: .utf8)

    if case .html(let welcome) = KramaSchemeResolver.resolve(url: URL(string: "krama://welcome")!) {
        #expect(welcome.contains("KramaWeb Engine Ready"))
    } else {
        Issue.record("expected welcome HTML")
    }

    if case .file(let resolvedFile, let mime) = KramaSchemeResolver.resolve(url: URL(string: "krama://local/hud.html")!, workspaceRoots: [dir]) {
        #expect(resolvedFile.standardizedFileURL == htmlURL.standardizedFileURL)
        #expect(mime.contains("text/html"))
    } else {
        Issue.record("expected local hud.html file")
    }

    if case .html(let jsonHTML) = KramaSchemeResolver.resolve(url: URL(string: "krama://local/state.json")!, workspaceRoots: [dir]) {
        #expect(jsonHTML.contains("0.75"))
    } else {
        Issue.record("expected JSON tree HTML")
    }

    if case .notFound = KramaSchemeResolver.resolve(url: URL(string: "krama://local/../../../etc/passwd")!, workspaceRoots: [dir]) {
        // Traversal cleanly rejected
    } else {
        Issue.record("traversal outside workspace root should fail")
    }

    // Sibling folder whose path shares the root's string prefix (e.g. /tmp/root vs /tmp/root-sibling)
    let siblingDir = URL(fileURLWithPath: dir.standardizedFileURL.path + "-sibling", isDirectory: true)
    try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: siblingDir) }
    let secretURL = siblingDir.appendingPathComponent("secret.txt")
    try "top-secret".write(to: secretURL, atomically: true, encoding: .utf8)
    let siblingRel = "../\(siblingDir.lastPathComponent)/secret.txt"
    if case .notFound = KramaSchemeResolver.resolve(url: URL(string: "krama://local/\(siblingRel)")!, workspaceRoots: [dir]) {
        // Sibling prefix bypass cleanly rejected
    } else {
        Issue.record("sibling folder with matching path prefix must not be readable via krama://local/")
    }
}

@Test func webBridgeParsesMessagesAndGeneratesThemeTokens() throws {
    #expect(WebBridgeMessage.parse(["type": "signal", "channel": "cutoff", "value": 0.42]) == .signal(channel: "cutoff", value: 0.42))
    #expect(WebBridgeMessage.parse(["type": "subscribe", "pattern": "/audio/*"]) == .subscribe(pattern: "/audio/*"))
    #expect(WebBridgeMessage.parse(["type": "sendShader", "code": "void main() {}", "title": "fx.fs"]) == .sendShader(code: "void main() {}", title: "fx.fs"))
    #expect(WebBridgeMessage.parse(["type": "selection", "text": "mainImage"]) == .selection(text: "mainImage"))
    if case .data(let ch, .object(let obj)) = WebBridgeMessage.parse(["type": "data", "channel": "xy", "payload": ["x": 0.25, "y": 0.8]]) {
        #expect(ch == "xy")
        #expect(obj["x"] == .number(0.25))
    } else {
        Issue.record("expected .data payload")
    }

    let pal = KramaConfig().theme.palette(terminal: KramaConfig().terminal, darkMode: true)
    let script = WebBridge.bridgeScript(nodeName: "hud.html", palette: pal)
    #expect(script.contains("window.krama"))
    #expect(script.contains("--krama-accent"))
    #expect(script.contains("hud.html"))
}

@Test func webCodeHighlighterColorsHTMLCSSJSAndJSON() {
    let htmlSpans = WebCodeHighlighter.spans("<div class=\"hud\"><!-- comment --></div>", language: .html)
    #expect(htmlSpans.contains { $0.kind == .keyword })
    #expect(htmlSpans.contains { $0.kind == .string })
    #expect(htmlSpans.contains { $0.kind == .comment })

    let cssSpans = WebCodeHighlighter.spans("body { color: #FF5500; padding: 12px; }", language: .css)
    #expect(cssSpans.contains { $0.kind == .type })
    #expect(cssSpans.contains { $0.kind == .constant })
    #expect(cssSpans.contains { $0.kind == .number })

    let jsSpans = WebCodeHighlighter.spans("const v = Math.sin(1.5); window.krama.emit('v', v);", language: .js)
    #expect(jsSpans.contains { $0.kind == .keyword })
    #expect(jsSpans.contains { $0.kind == .function })

    let jsonSpans = WebCodeHighlighter.spans("{\"bpm\": 128, \"on\": true}", language: .json)
    #expect(jsonSpans.contains { $0.kind == .type })
    #expect(jsonSpans.contains { $0.kind == .number })
    #expect(jsonSpans.contains { $0.kind == .constant })
}

@MainActor
@Test func webNodePullCaptureAndPipeStageParseCleanly() throws {
    let plan = try PipeParser.parse("web:hud.html |> bloom.fs --bind intensity=/web/hud.html/cutoff |> output:")
    #expect(plan.stages.count == 3)
    #expect(plan.stages[0].kind == .web)
    #expect(plan.stages[0].target == "hud.html")
    #expect(plan.stages[1].bindings.first?.address == "/web/hud.html/cutoff")
    #expect(Theme.PatchbayNodeCategory.category(forKind: "web") == .io)

    let context = try RenderContext()
    let web = WebNode(id: NodeID(), name: "hud.html", target: "krama://welcome", context: context)
    #expect(web.textureCaptureEnabled == false)
    #expect(web.outputTexture == nil)

    web.setTextureCaptureEnabled(true)
    #expect(web.textureCaptureEnabled == true)

    var receivedSignal: (String, Double)?
    web.onSignalEmitted = { ch, v in receivedSignal = (ch, v) }
    web.injectSignal("cutoff", value: 0.77)
    #expect(receivedSignal?.0 == "cutoff")
    #expect(receivedSignal?.1 == 0.77)
}

@MainActor
@Test func extractedShadertoyWithIChannel0CompilesAsBothGLSLAndISF() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-sh-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let shadertoy = """
    void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        vec2 uv = fragCoord / iResolution.xy;
        vec2 m = iMouse.xy / max(iResolution.xy, vec2(1.0));
        float ch = texture(iChannel0, uv + m * 0.1).r;
        fragColor = vec4(uv.x, uv.y, fract(iTime) * 0.5 + ch * 0.5, 1.0);
    }
    """
    let glslURL = dir.appendingPathComponent("fluid.glsl")
    try shadertoy.write(to: glslURL, atomically: true, encoding: .utf8)

    let fsSource = """
    /*{"DESCRIPTION":"Extracted","INPUTS":[]}*/
    \(shadertoy)
    void main() {
        vec4 fragColor = vec4(0.0);
        mainImage(fragColor, isf_FragNormCoord * RENDERSIZE);
        gl_FragColor = fragColor;
    }
    """
    let fsURL = dir.appendingPathComponent("fluid.fs")
    try fsSource.write(to: fsURL, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let glslNode = try ShaderNode(id: NodeID(), url: glslURL, context: context)
    #expect(glslNode.imageInputs.contains("iChannel0"))
    let fsNode = try ShaderNode(id: NodeID(), url: fsURL, context: context)
    #expect(fsNode.imageInputs.contains("iChannel0"))
    #expect(VaultStore.classifyKind(fileName: "index.html", ext: "html") == .document)
    #expect(VaultStore.classifyKind(fileName: "app.js", ext: "js") == .document)
    #expect(VaultStore.classifyKind(fileName: "scene.json", ext: "json") == .document)
}

@MainActor
@Test func extractFileURLsHandlesNSURLStringFileURLAndRemoteFiltering() throws {
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }

    let sample = URL(fileURLWithPath: "/tmp/webgl_animation_keyframes.html")
    pb.clearContents()
    pb.writeObjects([sample as NSURL])
    #expect(WebPaneView.extractFileURLs(from: pb) == [sample])

    let item = NSPasteboardItem()
    item.setString(sample.absoluteString, forType: .fileURL)
    let remote = NSPasteboardItem()
    remote.setString("https://threejs.org/examples/webgl_animation_keyframes.html", forType: .URL)
    pb.clearContents()
    pb.writeObjects([item, remote])
    let parsed = WebPaneView.extractFileURLs(from: pb)
    #expect(parsed == [sample.standardizedFileURL])

    pb.clearContents()
    pb.setPropertyList([sample.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
    #expect(WebPaneView.extractFileURLs(from: pb) == [sample.standardizedFileURL])
}

@MainActor
@Test func webNodeParsesEmbeddedISFInputsForThreeJSAndServesSchemeURLs() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-three-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let htmlURL = dir.appendingPathComponent("torus.html")
    let html = WebNode.starterThreeJSHTML(name: "torus")
    try html.write(to: htmlURL, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let web = WebNode(id: NodeID(), name: "torus.html", target: htmlURL.path, context: context)
    #expect(web.captureMode == "live")
    #expect(web.paramSpecs.contains { $0.name == "speed" && $0.local })
    #expect(web.paramSpecs.contains { $0.name == "wireframe" && $0.local })
    #expect(web.paramSpecs.contains { $0.name == "color" && $0.local })
    #expect(web.paramValue("speed") == .float(1.0))
    #expect(web.defaultValue("capture_mode") == .string("live"))

    web.setParam("speed", .float(2.5))
    #expect(web.paramValue("speed") == .float(2.5))

    let paramJS = WebBridge.paramScript(name: "speed", value: .float(2.5))
    #expect(paramJS?.contains("_setParam('speed', 2.5)") == true)

    let schemeURL = try #require(KramaSchemeResolver.schemeURL(forLocalFile: htmlURL))
    #expect(schemeURL.scheme == "krama")
    #expect(schemeURL.host == "file")
    #expect(KramaSchemeResolver.localFileURL(fromSchemeURL: schemeURL) == htmlURL.standardizedFileURL)
    #expect(KramaSchemeResolver.mimeType(forExtension: "glb") == "model/gltf-binary")
    #expect(KramaSchemeResolver.mimeType(forExtension: "js") == "application/javascript; charset=utf-8")
}

@Test func auditWebSecurityEscapingAndEmptyRootsAndSymlinkBlocks() throws {
    let trickyJSON = #"{"a'\"<script>alert(1)</script>": 1}"#
    let html = JSONTreeRenderer.htmlDocument(title: "tricky.json", jsonText: trickyJSON)
    #expect(!html.contains("<script>alert(1)</script>"))
    #expect(html.contains("&quot;"))

    let base = FileManager.default.temporaryDirectory.appendingPathComponent("krama-web-sec-\(UUID().uuidString)", isDirectory: true)
    let rootDir = base.appendingPathComponent("root", isDirectory: true)
    let outsideDir = base.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }

    let insideFile = rootDir.appendingPathComponent("ok.html")
    let outsideFile = outsideDir.appendingPathComponent("secret.html")
    try "<p>ok</p>".write(to: insideFile, atomically: true, encoding: .utf8)
    try "<p>secret</p>".write(to: outsideFile, atomically: true, encoding: .utf8)
    let symlinkInsideRoot = rootDir.appendingPathComponent("escape.html")
    try FileManager.default.createSymbolicLink(at: symlinkInsideRoot, withDestinationURL: outsideFile)

    let insideScheme = try #require(KramaSchemeResolver.schemeURL(forLocalFile: insideFile))
    if case .notFound = KramaSchemeResolver.resolve(url: insideScheme, workspaceRoots: []) {
    } else {
        Issue.record("empty workspaceRoots must deny krama://file/")
    }

    let symlinkScheme = try #require(KramaSchemeResolver.schemeURL(forLocalFile: symlinkInsideRoot))
    if case .notFound = KramaSchemeResolver.resolve(url: symlinkScheme, workspaceRoots: [rootDir]) {
    } else {
        Issue.record("symlink escaping workspaceRoots must be denied")
    }

    // sendShader save dialogs are only allowed from trusted krama:// and file:// origins
    #expect(WebPaneView.allowsSendShader(originProtocol: "krama"))
    #expect(WebPaneView.allowsSendShader(originProtocol: "file"))
    #expect(WebPaneView.allowsSendShader(originProtocol: "KRAMA"))
    #expect(!WebPaneView.allowsSendShader(originProtocol: "https"))
    #expect(!WebPaneView.allowsSendShader(originProtocol: "http"))
    #expect(!WebPaneView.allowsSendShader(originProtocol: "data"))
    #expect(!WebPaneView.allowsSendShader(originProtocol: ""))
}
