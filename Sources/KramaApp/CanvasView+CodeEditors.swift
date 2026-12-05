import AppKit
import KramaCommands
import KramaCore
import KramaRender
import KramaTerminal
import KramaWeb
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
extension CanvasView {
    // MARK: Code editors (KRAMA_SPEC.md Phase 3 step 7)

    /// Open code editor panes by node.

    /// The shader pane showing a file, if one is open.
    func shaderShowing(_ url: URL) -> ShaderNode? {
        panes.values.lazy.compactMap { $0 as? ShaderNode }.first { $0.url.standardizedFileURL == url }
    }

    func documentShowing(_ url: URL) -> DocumentNode? {
        panes.values.lazy.compactMap { $0 as? DocumentNode }.first { $0.url.standardizedFileURL == url }
    }

    /// The selected pane's shader file, for the inspector's Fork / Code actions.

    /// Any forkable file for the selected pane (shader, image, video, or document).
    var focusedForkableFile: String? {
        focused.flatMap { id in
            if let s = panes[id] as? ShaderNode { return s.url.path }
            if let img = panes[id] as? ImageNode { return img.url.path }
            if let vid = panes[id] as? VideoNode { return vid.url.path }
            if let doc = panes[id] as? DocumentNode { return doc.url.path }
            return nil
        }
    }

    /// The selected pane's editable text/markdown/web file, for the inspector's Edit action.
    var focusedDocumentFile: String? {
        focused.flatMap {
            if let doc = panes[$0] as? DocumentNode, doc.kind != .pdf { return doc.url.path }
            if let web = panes[$0] as? WebNode, let fu = web.fileURL { return fu.path }
            return nil
        }
    }

    /// The selected pane's editable file (shader source or text/markdown document).

    /// `krm code <file>`: edit a file in a pane beside the selected one. A shader not yet
    /// shown also opens as a preview, so each Cmd+S shows the result. Returns the name.
    func openCode(path: String) throws -> String {
        if showModeState.isActive {
            throw CommandError("code editors are disabled while Show Mode is active")
        }
        let expandedPath = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw CommandError("cannot read \(path)") }
        if let (id, _) = editors.first(where: { $0.value.url == url }) {  // already open: select it
            focused = id
            return graph.snapshot.nodes[id]?.name ?? ""
        }
        let editor: CodeEditor
        do { editor = try CodeEditor(url: url, config: config) } catch { throw CommandError("\(path) is not text (UTF-8) that krama can edit") }
        let record = NodeRecord(name: graph.snapshot.uniqueName("code-" + url.lastPathComponent), kind: "code", params: ["file": .string(url.path)])
        let id = try graph.add(record)
        editors[id] = editor
        addSubview(editor.view)
        editor.onFocus = { [weak self] in if self?.focused != id { self?.focused = id } }
        editor.errorSource = { [weak self] in self?.shaderShowing(url)?.errorText }
        editor.onLiveText = { [weak self] text in
            self?.shaderShowing(url)?.compileUnsaved(text)
            self?.documentShowing(url)?.setLiveText(text)
            self?.webShowing(url)?.reloadWithLiveText(text)
        }
        editor.onSave = { [weak self] savedURL in
            self?.reloadWebNodes(for: savedURL)
        }
        editor.autoSave = config.codeAutoSave
        editor.textView.onDropFiles = { [weak self] urls, windowPoint in
            self?.handleDroppedFileURLs(urls, atWindowPoint: windowPoint) ?? false
        }
        editor.onAskAgent = { [weak self] instruction in self?.sendEditorPromptToAgent(editorId: id, url: url, instruction: instruction) }
        labels[id] = makeTag(record.name, kind: record.kind)  // before placing: the layout keeps room for the tag above the text
        let pane = CodePane(id: id)
        pane.picture = { [weak self] in self?.config.codeOverShader == true ? self?.shaderShowing(url)?.outputTexture : nil }
        editor.setOverShader(config.codeOverShader)
        place(pane, sideBySide: true, focus: true)
        window?.makeFirstResponder(editor.textView)  // again now it is laid out; the first try comes too early
        if shaderShowing(url) == nil, Self.previewKind(for: url) == "shader" { _ = try? preview(path: url.path) }
        return record.name
    }

    /// `krm fork <node> [--out <file>]`: clone a shader, image, video, or document pane to a new file
    /// and open it beside the original, copying its settings and image input wires.
    func forkShader(_ name: String, out: String? = nil) throws -> JSONValue {
        if showModeState.isActive {
            throw CommandError("cannot fork panes while Show Mode is active")
        }
        let id = try node(named: name)
        let nodeName = graph.snapshot.nodes[id]?.name ?? name
        let sourceURL: URL
        let liveShaderSource: String?
        if let shader = panes[id] as? ShaderNode {
            sourceURL = shader.url
            liveShaderSource = !shader.goodSource.isEmpty ? shader.goodSource : (try? String(contentsOf: shader.url, encoding: .utf8)) ?? ""
        } else if let img = panes[id] as? ImageNode {
            sourceURL = img.url
            liveShaderSource = nil
        } else if let vid = panes[id] as? VideoNode {
            sourceURL = vid.url
            liveShaderSource = nil
        } else if let doc = panes[id] as? DocumentNode {
            sourceURL = doc.url
            liveShaderSource = nil
        } else {
            throw CommandError("\(nodeName) cannot be forked (only shaders, images, videos, and documents support fork)")
        }

        let ext = sourceURL.pathExtension
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let folder = sourceURL.deletingLastPathComponent()
        let dest: URL
        if let out, !out.isEmpty {
            dest = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        } else {
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            var candidate = folder.appendingPathComponent("\(stem)-fork\(suffix)")
            var index = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = folder.appendingPathComponent("\(stem)-fork-\(index)\(suffix)")
                index += 1
            }
            dest = candidate
        }
        guard !FileManager.default.fileExists(atPath: dest.path) else {
            throw CommandError("\(dest.path) already exists")
        }
        do {
            if let sourceText = liveShaderSource {
                try sourceText.write(to: dest, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.copyItem(at: sourceURL, to: dest)
            }
        } catch {
            throw CommandError("could not write \(dest.path): \(error.localizedDescription)")
        }
        let newName = try preview(path: dest.path)
        let newID = try node(named: newName)
        let priority = ["lock_aspect", "crop_left", "crop_right", "crop_top", "crop_bottom",
                        "trim_start", "trim_end", "start_sec", "end_sec"]
        let specs = paramSpecs(id).sorted { a, b in
            let ia = priority.firstIndex(of: a.name) ?? priority.count
            let ib = priority.firstIndex(of: b.name) ?? priority.count
            return ia < ib
        }
        for spec in specs {
            if let value = paramValue(id, spec.name) {
                if let def = (panes[id] as? DefaultValueProviding)?.defaultValue(spec.name), def == value {
                    continue
                }
                try? apply(value, to: spec.name, of: newID, recordUndo: false)
            }
        }
        for wire in graph.snapshot.wires where wire.to == id {
            if let srcName = graph.snapshot.nodes[wire.from]?.name {
                _ = try? connect(srcName, to: newName, input: wire.toPort)
            }
        }
        focused = newID
        needsPresent = true
        return .object(["name": .string(newName), "file": .string(dest.path)])
    }

    /// `krm kind <kind>`: built-in common + kind settings in `/* krama ... */` header format.
    func kindHeader(_ kindName: String) throws -> String {
        let kind = kindName.lowercased().trimmingCharacters(in: .whitespaces)
        let kindSpecs: [ParamSpec]
        switch kind {
        case "shader":
            kindSpecs = [ParamSpec("paused", .bool, "stop time and hold the current frame", group: "Playback"),
                         ParamSpec("speed", .number(0...4), "how fast time runs, 1 is normal", group: "Playback")]
        case "video":
            kindSpecs = [ParamSpec("paused", .bool, "stop and hold the current frame", group: "Playback"),
                         ParamSpec("muted", .bool, "no sound", group: "Sound"),
                         ParamSpec("volume", .number(0...1), "sound level", group: "Sound"),
                         ParamSpec("speed", .number(0.25...4), "playback speed, 1 is normal", group: "Playback"),
                         ParamSpec("loop", .bool, "start again at the end", group: "Playback"),
                         ParamSpec("start_sec", .number(0...3600), "start time (in-point) in seconds", group: "Trim"),
                         ParamSpec("end_sec", .number(0.05...3600), "end time (out-point) in seconds", group: "Trim"),
                         ParamSpec("trim_start", .number(0...0.95), "trim fraction from beginning (0 to 0.95)", group: "Trim"),
                         ParamSpec("trim_end", .number(0...0.95), "trim fraction from end (0 to 0.95)", group: "Trim")]
                + MediaTransform.paramSpecs
        case "audio":
            kindSpecs = [ParamSpec("paused", .bool, "stop playing", group: "Playback"),
                         ParamSpec("muted", .bool, "no sound (the spectrum keeps moving)", group: "Sound"),
                         ParamSpec("volume", .number(0...1), "sound level", group: "Sound"),
                         ParamSpec("loop", .bool, "start again at the end", group: "Playback"),
                         ParamSpec("speed", .number(0.5...2), "tempo; the pitch stays the same", group: "Playback"),
                         ParamSpec("pitch", .number(-12...12), "in semitones; the tempo stays the same", group: "Sound"),
                         ParamSpec("pan", .number(-1...1), "-1 left, 0 centre, 1 right", group: "Sound"),
                         ParamSpec("bass", .number(-12...12), "low frequencies, in dB", group: "Sound"),
                         ParamSpec("mid", .number(-12...12), "middle frequencies, in dB", group: "Sound"),
                         ParamSpec("treble", .number(-12...12), "high frequencies, in dB", group: "Sound"),
                         ParamSpec("reverse", .bool, "play backwards", group: "Playback")]
        case "text", "markdown", "pdf":
            kindSpecs = [ParamSpec("zoom", .number(0.5...3), "text and page size, 1 is normal", group: "Document")]
                + (kind == "pdf" ? [ParamSpec("page", .number(1...100), "jump to this page", group: "Document")] : [])
        case "image":
            kindSpecs = [ParamSpec("width", .number(16...4096), "output width in pixels", group: "Resize"),
                         ParamSpec("height", .number(16...4096), "output height in pixels", group: "Resize"),
                         ParamSpec("lock_aspect", .bool, "preserve aspect ratio when resizing", group: "Resize")]
                + MediaTransform.paramSpecs
        case "terminal":
            kindSpecs = []
        default:
            throw CommandError("unknown kind '\(kindName)'. Try: shader, video, audio, image, text, markdown, pdf, terminal")
        }
        let all = ParamSpec.drawing + (kind == "terminal" ? [] : ParamSpec.framing) + kindSpecs
        var lines = ["/* krama", "kind = \"\(kind)\"", "about = \"Built-in common + \(kind) settings (reserved names for [settings.<name>])\""]
        for spec in all {
            lines.append("")
            lines.append("[settings.\(spec.name)]")
            switch spec.kind {
            case .number(let r):
                lines.append("type = \"number\"")
                lines.append("range = \"\(r.lowerBound)...\(r.upperBound)\"")
                if case .float(let d)? = ParamSpec.drawingDefaults[spec.name] { lines.append("default = \(d)") }
            case .bool:
                lines.append("type = \"switch\"")
                if case .bool(let d)? = ParamSpec.drawingDefaults[spec.name] { lines.append("default = \(d)") }
            case .choice(let options):
                lines.append("type = \"choice\"")
                lines.append("options = \"\(options.joined(separator: ", "))\"")
                if case .string(let d)? = ParamSpec.drawingDefaults[spec.name] { lines.append("default = \"\(d)\"") }
            case .color:
                lines.append("type = \"colour\"")
                if case .string(let d)? = ParamSpec.drawingDefaults[spec.name] { lines.append("default = \"\(d)\"") }
            case .text:
                lines.append("type = \"text\"")
                if case .string(let d)? = ParamSpec.drawingDefaults[spec.name] { lines.append("default = \"\(d)\"") }
            }
            lines.append("group = \"\(spec.group)\"")
            lines.append("about = \"\(spec.summary)\"")
        }
        lines.append("*/")
        return lines.joined(separator: "\n")
    }

    /// `krm new <file>`: write a starter shader (`.metal`, `.glsl`, `.frag`, `.fs`) or Three.js HTML sketch (`.html`, `.htm`).
    func newShader(path: String) throws -> String {
        let raw = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let url = raw.pathExtension.isEmpty ? raw.appendingPathExtension(config.codeDefaultFormat) : raw
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw CommandError("\(url.path) already exists")
        }
        let ext = url.pathExtension.lowercased()
        let baseName = url.deletingPathExtension().lastPathComponent
        let source: String
        if ext == "html" || ext == "htm" {
            source = WebNode.starterThreeJSHTML(name: baseName)
        } else {
            do {
                source = try ShaderNode.starterSource(for: ext, name: baseName)
            } catch {
                throw CommandError("\(error)")
            }
        }
        do { try source.write(to: url, atomically: true, encoding: .utf8) } catch {
            throw CommandError("could not write \(url.path): \(error.localizedDescription)")
        }
        return url.path
    }

    /// `krm check <file>`: validate the header and compile the shader without opening a pane.
    func checkShader(path: String) throws -> JSONValue {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw CommandError("cannot read \(path)") }
        do {
            let info = try ShaderNode.check(url: url, context: context)
            return .object([
                "status": .string("ok"),
                "file": .string(url.path),
                "type": .string(info.kind),
                "inputs": .array(info.inputs.map(JSONValue.string)),
                "settings": .array(info.settings.map { .string($0.name) }),
            ])
        } catch {
            throw CommandError("\(error)")
        }
    }

    /// A node by name; `@sel` is the selected (focused) pane.
    func nodeName(_ id: NodeID) -> String? { graph.snapshot.nodes[id]?.name }

    func node(named name: String) throws -> NodeID {
        if name == "@sel" {
            guard let focused else { throw CommandError("nothing is selected") }
            return focused
        }
        guard let record = graph.snapshot.node(named: name) else {
            throw CommandError("no node named '\(name)'. Run 'krm ls' to see the names.")
        }
        return record.id
    }

    func syncCamera3DTargets(_ camNode: Camera3DNode, id: NodeID, snapshot: GraphSnapshot) {
        var available: [(name: String, position: SIMD3<Float>)] = []
        for nid in allPanes {
            guard let name = snapshot.nodes[nid]?.name else { continue }
            if let model = panes[nid] as? Model3DNode {
                let box = model.worldBoundingBox(usingTransform: true)
                let center = (box.min + box.max) * 0.5
                available.append((name: name, position: center))
            } else if let light = panes[nid] as? Light3DNode {
                available.append((name: name, position: light.worldPosition))
            }
        }
        let targetWire = snapshot.wires.first { $0.to == id && $0.toPort == "target" }
        let wired: (name: String, position: SIMD3<Float>)? = targetWire.flatMap { wire in
            guard let name = snapshot.nodes[wire.from]?.name else { return nil }
            if let model = panes[wire.from] as? Model3DNode {
                let box = model.worldBoundingBox(usingTransform: true)
                return (name: name, position: (box.min + box.max) * 0.5)
            }
            if let light = panes[wire.from] as? Light3DNode {
                return (name: name, position: light.worldPosition)
            }
            return nil
        }
        camNode.setTargetContext(wired: wired, available: available)
    }

    func syncRender3DCameras(_ renderNode: Render3DNode, id: NodeID, snapshot: GraphSnapshot) {
        let sceneCameras: [(name: String, descriptor: Camera3DDescriptor)] = allPanes.compactMap { cid in
            guard let cam = panes[cid] as? Camera3DNode,
                  let name = snapshot.nodes[cid]?.name else { return nil }
            return (name: name, descriptor: cam.descriptor)
        }
        let camWire = snapshot.wires.first { $0.to == id && $0.toPort == "camera" }
        let wiredCamNode = camWire.flatMap { panes[$0.from] as? Camera3DNode }
        let wiredCam: (name: String, descriptor: Camera3DDescriptor)? = camWire.flatMap { wire in
            guard let cam = panes[wire.from] as? Camera3DNode,
                  let name = snapshot.nodes[wire.from]?.name else { return nil }
            return (name: name, descriptor: cam.descriptor)
        }
        let sc = stage3DLiveCamera
        let stageDesc = Camera3DDescriptor(
            id: NodeID(),
            mode: .orbit,
            projection: .perspective,
            eyePosition: sc.eyePosition(),
            target: sc.target,
            fov: Float(sc.fov),
            orthoScale: 4.0,
            near: 0.05,
            far: 180.0,
            rollDegrees: 0,
            autoFocus: true,
            focusDistance: Float(sc.distance),
            revision: stage3DLiveCameraRevision
        )
        let selectedName: String = {
            if case .string(let s)? = renderNode.paramValue("camera") { return s }
            return "Internal"
        }()
        let camIndex: Int = {
            if case .float(let v)? = renderNode.paramValue("camera_index") { return max(0, Int(v.rounded())) }
            return 0
        }()
        let selectedCamAnimated: Bool = {
            if let wiredCamNode { return wiredCamNode.isTurntableActive }
            if camIndex > 0 {
                let camNodes = allPanes.compactMap { panes[$0] as? Camera3DNode }
                if !camNodes.isEmpty {
                    return camNodes[(camIndex - 1) % camNodes.count].isTurntableActive
                }
            }
            if selectedName == "3D Stage" { return sc.turntable && abs(sc.turntableSpeed) > 0.01 }
            if selectedName != "Internal" {
                return allPanes.compactMap { cid -> Camera3DNode? in
                    guard snapshot.nodes[cid]?.name.caseInsensitiveCompare(selectedName) == .orderedSame else { return nil }
                    return panes[cid] as? Camera3DNode
                }.first?.isTurntableActive ?? false
            }
            return false
        }()
        renderNode.setCameraContext(
            wired: wiredCam,
            available: sceneCameras,
            stageCamera: stageDesc,
            animated: selectedCamAnimated
        )
    }

    func paramSpecs(_ id: NodeID) -> [ParamSpec] {
        if editors[id] != nil { return [] }  // an editor draws no picture: nothing to set
        if let camNode = panes[id] as? Camera3DNode {
            syncCamera3DTargets(camNode, id: id, snapshot: graph.snapshot)
        }
        if let renderNode = panes[id] as? Render3DNode {
            syncRender3DCameras(renderNode, id: id, snapshot: graph.snapshot)
        }
        let sigSpecs = parameterSpecsForSignalNode(id)
        let ownSpecs = !sigSpecs.isEmpty ? sigSpecs : (panes[id]?.paramSpecs ?? [])
        let ownNames = Set(ownSpecs.map(\.name))
        let shared = (ParamSpec.drawing + (terminal(id) == nil ? ParamSpec.framing : [])).filter { !ownNames.contains($0.name) }
        return shared + ownSpecs
    }

    /// True when the node defines `name` in its own `paramSpecs` (e.g. `MaskNode.invert`, `MaskNode.opacity`,
    /// `Shape2DNode.invert`, `BlendNode.opacity`, `SplatNode.opacity`), overriding shared Workbench drawing params.
    func isNodeOwnedParam(_ id: NodeID, _ name: String) -> Bool {
        guard let pane = panes[id] else { return false }
        return pane.paramSpecs.contains(where: { $0.name == name })
    }

    func paramValue(_ id: NodeID, _ name: String) -> ParamValue? {
        if !isNodeOwnedParam(id, name), let fallback = ParamSpec.drawingDefaults[name] {
            return patched[id]?[name] ?? graph.snapshot.nodes[id]?.params[name] ?? fallback
        }
        return panes[id]?.paramValue(name) ?? patched[id]?[name] ?? graph.snapshot.nodes[id]?.params[name]
    }

    func number(_ id: NodeID, _ name: String) -> Double {
        if case .float(let v)? = paramValue(id, name) { return v }
        return 0
    }
    func flag(_ id: NodeID, _ name: String) -> Bool { paramValue(id, name) == .bool(true) }
    func text(_ id: NodeID, _ name: String) -> String {
        if case .string(let v)? = paramValue(id, name) { return v }
        return ""
    }

    func colorAdjust(_ id: NodeID) -> ColorAdjust {
        var a = ColorAdjust()
        if !isNodeOwnedParam(id, "brightness") { a.brightness = Float(number(id, "brightness")) }
        if !isNodeOwnedParam(id, "contrast") { a.contrast = Float(number(id, "contrast")) }
        if !isNodeOwnedParam(id, "saturation") { a.saturation = Float(number(id, "saturation")) }
        if !isNodeOwnedParam(id, "hue") { a.hueDegrees = Float(number(id, "hue")) }
        if !isNodeOwnedParam(id, "invert") { a.invert = flag(id, "invert") }
        if !isNodeOwnedParam(id, "tint"), let t = KramaCore.RGBColor(hex: text(id, "tint")) {
            a.tint = SIMD3(Float(t.r), Float(t.g), Float(t.b))
            a.tintAlpha = Float(t.a)
        }
        return a
    }

    /// `krm rename`: give a node a new name, and its tag the new name too.
    func rename(_ name: String, to newName: String) throws {
        if showModeState.isActive {
            throw CommandError("cannot rename panes while Show Mode is active")
        }
        let id = try node(named: name)
        let oldName = graph.snapshot.nodes[id]?.name ?? name
        do { try graph.rename(id, to: newName) } catch GraphError.duplicateName(let taken) {
            throw CommandError("'\(taken)' is already the name of another node")
        } catch GraphError.invalidName {
            throw CommandError("a name cannot be empty or start with @")
        }
        if labels[id] != nil {
            labels[id] = makeTag(newName, kind: graph.snapshot.nodes[id]?.kind ?? "document")
        }
        syphonPublishers[id]?.updateName("\(config.syphonServerPrefix) - \(newName)")
        patches.renameNode(oldName, to: newName)  // patches follow the node
        controlSurface.renameNode(from: oldName, to: newName)
        history.renameNode(oldName, to: newName)
        let oldPrefix = "/node/\(oldName)/"
        let newPrefix = "/node/\(newName)/"
        for i in cueStack.cues.indices {
            var updatedTargets: [String: ParamValue] = [:]
            for (k, v) in cueStack.cues[i].targets {
                let nk = k.hasPrefix(oldPrefix) ? (newPrefix + k.dropFirst(oldPrefix.count)) : k
                updatedTargets[nk] = v
            }
            cueStack.cues[i].targets = updatedTargets
        }
        for (slotKey, clip) in showDeck.clips where clip.nodeName == oldName {
            var nextClip = clip
            nextClip.nodeName = newName
            showDeck.clips[slotKey] = nextClip
        }
        emit("pane_renamed", ["old": .string(oldName), "name": .string(newName)])
        needsPresent = true
    }

    func json(_ value: ParamValue?) -> JSONValue {
        switch value {
        case .float(let n)?: return .number((n * 10000).rounded() / 10000)  // hide float rounding noise
        case .bool(let b)?: return .bool(b)
        case .int(let n)?: return .number(Double(n))
        case .string(let s)?: return .string(s)
        case nil: return .null
        }
    }

    /// `krm get`: a node's settings with their current values and what each may be.
    /// `krm get`: the node's name, kind, file ending, and every setting with its value.
    func settings(of name: String) throws -> JSONValue {
        let id = try node(named: name)
        guard let record = graph.snapshot.nodes[id] else { throw CommandError("no node named \(name)") }
        var result: [String: JSONValue] = ["name": .string(record.name), "kind": .string(record.kind)]
        if let ending = Self.fileEnding(record) { result["type"] = .string(ending) }
        if !inputs(of: id).isEmpty {
            result["inputs"] = .object(Dictionary(uniqueKeysWithValues: inputs(of: id).map { ($0.input, $0.source.isEmpty ? .null : .string($0.source)) }))
        }
        result["settings"] = .object(Dictionary(uniqueKeysWithValues: paramSpecs(id).map { spec in
            (spec.name, .object(["value": json(paramValue(id, spec.name)), "allowed": .string(spec.allowed), "about": .string(spec.summary),
                                 "local": .bool(spec.local)]))
        }))
        return .object(result)
    }

    /// ".png", ".mov", ".metal" for a node made from a file; nil for one that has no file.
    static func fileEnding(_ record: NodeRecord) -> String? {
        guard case .string(let file)? = record.params["file"] else { return nil }
        let ext = URL(fileURLWithPath: file).pathExtension.lowercased()
        return ext.isEmpty ? nil : "." + ext
    }

    /// `krm edit`: change one setting of a node. Returns the value now in effect.
    func edit(_ name: String, _ param: String, _ text: String) throws -> JSONValue {
        let id = try node(named: name)
        let specs = paramSpecs(id)
        guard let spec = specs.first(where: { $0.name == param }) else {
            throw CommandError("\(graph.snapshot.nodes[id]?.name ?? name) has no setting '\(param)'. It has: \(specs.map(\.name).joined(separator: ", "))")
        }
        let value: ParamValue
        do { value = try spec.parse(text) } catch { throw CommandError("\(error)") }
        try apply(value, to: param, of: id)
        return json(paramValue(id, param))
    }

    /// The one place a setting changes, for `krm edit` and the inspector alike.
    func apply(_ value: ParamValue, to param: String, of id: NodeID, recordUndo: Bool = true) throws {
        let old = paramValue(id, param)
        if ParamSpec.drawingDefaults[param] == nil || isNodeOwnedParam(id, param) {
            panes[id]?.setParam(param, value)
        }
        if let mix = panes[id] as? MixNode, param == "layers" {
            try? graph.setInputs(id, mix.expectedInputPorts)
        }
        if let surface = panes[id] as? SurfaceNode, param == "slices" {
            try? graph.setInputs(id, surface.expectedInputPorts)
        }
        try graph.setParam(id, param, value)  // remembered with the node, for ls and (later) saving
        if let kind = graph.snapshot.nodes[id]?.kind, (kind == "value" || kind == "random"), param == "type", case .string(let newType) = value {
            let params = graph.snapshot.nodes[id]?.params ?? [:]
            if kind == "value" {
                let lo: Double = { if case .float(let v)? = params["min"] { return v }; return 0 }()
                let hi: Double = { if case .float(let v)? = params["max"] { return v }; return 1 }()
                let coerced = SignalNodeEngine.coercedValueParam(forType: newType, current: params["value"], min: lo, max: hi)
                try? graph.setParam(id, "value", coerced)
            }
            let nextOutputs = SignalNodeEngine.outputPorts(for: kind, params: graph.snapshot.nodes[id]?.params ?? [:])
            try? graph.setOutputs(id, nextOutputs)
            onPatchbayChanged?()
        }
        if let ramp = panes[id] as? RampNode {
            if param == "stops" {
                if let s = ramp.paramValue("start_color") { try? graph.setParam(id, "start_color", s) }
                if let e = ramp.paramValue("end_color") { try? graph.setParam(id, "end_color", e) }
            } else if param == "start_color" || param == "end_color" {
                if let stopsVal = ramp.paramValue("stops") { try? graph.setParam(id, "stops", stopsVal) }
            }
        }
        if recordUndo, let old { settingsUndo.record(node: id, setting: param, old: old, new: value) }
        if old != value { emit("setting_changed", ["node": nameJSON(id), "setting": .string(param), "old": json(old), "new": json(value)]) }
        needsPresent = true
    }

}
