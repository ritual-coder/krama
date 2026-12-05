import AppKit
import CoreImage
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
    // MARK: Commands (called by the registry; see registerCommands)

    /// Show a file as a node in a new pane beside the focused one. Returns the node's name.
    func preview(path: String, muted: Bool? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot open new files while Show Mode is active")
        }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isReadableFile(atPath: path) else { throw CommandError("cannot read \(path)") }
        guard let kind = Self.previewKind(for: url) else {
            throw CommandError("cannot preview .\(url.pathExtension.lowercased()) files: images, video, audio, text, Markdown, PDF and .metal/.glsl/.fs shaders only")
        }

        if kind == "pd" { return try openPdPatchFile(path: path) }
        if kind == "web" { return try openWeb(target: path, name: url.lastPathComponent) }
        if kind == "code" { return try openCode(path: path) }
        // Named after the file, so the name on screen is the one to type: `krm rm clip.mov`.
        let initialInputs: [KramaCore.Port] = switch kind {
        case "model":
            [KramaCore.Port("material", .data)] + Model3DNode.inputPortNames.map { KramaCore.Port($0, .texture) }
        case "lut":
            LUTNode.inputPortNames.map { KramaCore.Port($0, .texture) }
        default:
            []
        }
        let initialOutputs: [KramaCore.Port] = switch kind {
        case "model", "splat": [KramaCore.Port("geo", .geometry), KramaCore.Port("out", .texture)]
        case "audio": [KramaCore.Port("out", .texture), KramaCore.Port("rms", .signal), KramaCore.Port("sub", .signal), KramaCore.Port("bass", .signal), KramaCore.Port("mid", .signal), KramaCore.Port("high", .signal)]
        default: [KramaCore.Port("out", .texture)]
        }
        let record = NodeRecord(name: graph.snapshot.uniqueName(url.lastPathComponent), kind: kind,
                                inputs: initialInputs, outputs: initialOutputs,
                                params: ["file": .string(path)])
        let id = try graph.add(record)
        let isMuted = muted ?? config.mutePreviewsByDefault
        do {
            let node: CanvasNode
            switch kind {
            case "video": node = try VideoNode(id: id, url: url, context: context, muted: isMuted)
            case "audio":
                let nodeName = record.name
                node = try AudioNode(id: id, url: url, context: context, muted: isMuted) { [weak self] message in
                    self?.patchbayState.logCommand("# \(nodeName): \(message)")
                    self?.emit("audio_error", ["name": .string(nodeName), "error": .string(message)])
                    self?.onPatchbayChanged?()
                }
            case "shader": node = try ShaderNode(id: id, url: url, context: context)
            case "lut": node = LUTNode(id: id, url: url, context: context)
            case "splat": node = try SplatNode(id: id, url: url, context: context)
            case "model":
                let existingModels = panes.values.compactMap { $0 as? Model3DNode }.count
                let model = try Model3DNode(id: id, asyncLoadingURL: url, context: context) { [weak self] in
                    self?.needsPresent = true
                    self?.onPatchbayChanged?()
                }
                let initialPos = Stage3DRenderer.suggestedInitialPosition(existingCount: existingModels)
                if initialPos != .zero {
                    model.setParam("pos_x", .float(Double(initialPos.x)))
                    try? graph.setParam(id, "pos_x", .float(Double(initialPos.x)))
                }
                model.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                node = model
            case "text", "markdown", "pdf":
                node = try DocumentNode(id: id, url: url, kind: DocumentNode.Kind(rawValue: kind)!, context: context, style: documentStyle)
            default: node = try ImageNode(id: id, url: url, context: context)
            }
            if let shader = node as? ShaderNode { try syncInputs(id, shader) }
            try placeVisualNode(node, record: record, id: id)
            if kind == "image" || kind == "video" {
                try? graph.setParam(id, "fit", .string(config.defaultMediaFit))
            }
            if kind == "video", !config.videoLoopByDefault {
                node.setParam("loop", .bool(false))
                try? graph.setParam(id, "loop", .bool(false))
            }
        } catch {
            try? graph.remove(id)  // do not leave a record without a live node
            throw CommandError("\(error)")
        }
        return record.name
    }

    /// Visual preview panes currently visible in the Workbench layout (excluding terminals & code editors).
    func visiblePreviewPaneIDs() -> [NodeID] {
        guard let layout = paneLayout else { return [] }
        return layout.panes.filter { id in
            guard let kind = graph.snapshot.nodes[id]?.kind else { return false }
            return kind != "terminal" && kind != "code"
        }
    }

    /// Places a newly opened visual preview node into a balanced binary tree (BSP) of preview panes,
    /// splitting the largest existing preview along its longest axis instead of stacking in a narrow column.
    func placeVisualNode(_ node: CanvasNode, record: NodeRecord, id: NodeID, autoPublish: Bool = true) throws {
        let existingPreviews = Set(visiblePreviewPaneIDs())
        if let layout = paneLayout, !existingPreviews.isEmpty {
            panes[node.id] = node
            startValues[node.id] = Dictionary(uniqueKeysWithValues: node.paramSpecs.compactMap { s in node.paramValue(s.name).map { (s.name, $0) } })
            paneLayout = layout.insertingBalanced(
                node.id,
                in: layoutArea,
                among: existingPreviews,
                evenSplits: !config.resizableSplits
            )
            emit("pane_opened", ["name": nameJSON(node.id), "kind": .string(record.kind)])
            if focused == nil { focused = node.id }
            fitToView()
        } else {
            place(node, splitting: nil, sideBySide: true, focus: false)
        }
        lastPreview = id
        labels[id] = makeTag(record.name, kind: record.kind)
        assignPatchbayPositionOnCreate(for: id)
        if autoPublish && config.syphonAutoPublish {
            try? graph.setParam(id, "publish_syphon", .bool(true))
        }
        if patchbayState.activeLens == .patchbay {
            onPatchbayNodeCreated?(id)
            onPatchbayChanged?()
        }
        if externalClock.source == .ltc && (node is AudioNode || node is AudioBandsNode) {
            refreshLTCAudioTap()
        }
    }

    /// Re-organizes all visible panes into a fresh balanced binary tree (BSP) layout.
    /// When Terminal/Code panes are open alongside visual previews, keeps Terminal/Code on the
    /// left and builds a balanced binary tree for all preview panes on the right.
    @objc func arrangeBinaryTree(_ sender: Any?) {
        guard let current = paneLayout else { return }
        let ordered = current.panes
        guard ordered.count >= 2 else { return }
        let area = layoutArea
        let safeArea = (area.width > 1 && area.height > 1) ? area : CGRect(x: 0, y: 0, width: 1600, height: 900)

        let textPanes = ordered.filter { id in
            let kind = graph.snapshot.nodes[id]?.kind ?? ""
            return kind == "terminal" || kind == "code"
        }
        let previewPanes = ordered.filter { !textPanes.contains($0) }

        if !textPanes.isEmpty && !previewPanes.isEmpty {
            let (leftRect, rightRect) = safeArea.divided(atDistance: (safeArea.width * 0.5).rounded(), from: .minXEdge)
            if let leftTree = PaneLayout.balancedBinaryTree(panes: textPanes, in: leftRect),
               let rightTree = PaneLayout.balancedBinaryTree(panes: previewPanes, in: rightRect) {
                paneLayout = .split(sideBySide: true, ratio: 0.5, first: leftTree, second: rightTree)
            }
        } else if let balanced = PaneLayout.balancedBinaryTree(panes: ordered, in: safeArea) {
            paneLayout = balanced
        }
        fitToView()
        onGraphAction?()
    }

    /// `krm web open <url-or-file>`: create an interactive `WebNode` pane (HTML/WebGL/URL/JSON).
    @discardableResult
    func openWeb(target: String = "krama://welcome", name requestedName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot open Web panes while Show Mode is active")
        }
        let normalized = WebPaneView.normalizeInput(target)
        let fallbackTitle: String = {
            if let u = URL(string: normalized) {
                if u.isFileURL { return u.lastPathComponent }
                if let host = u.host, !host.isEmpty { return host }
            }
            return "web"
        }()
        let baseName = (requestedName?.isEmpty == false ? requestedName! : fallbackTitle)
        var initialParams: [String: ParamValue] = ["url": .string(normalized)]
        let expanded = (target.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") && FileManager.default.fileExists(atPath: expanded) {
            initialParams["file"] = .string(expanded)
        }
        let record = NodeRecord(
            name: graph.snapshot.uniqueName(baseName),
            kind: "web",
            inputs: [],
            outputs: [Port("out", .texture), Port("signal", .signal), Port("data", .data)],
            params: initialParams
        )
        let id = try graph.add(record)
        let node = WebNode(
            id: id,
            name: record.name,
            target: target,
            context: context,
            workspaceRootsProvider: { [weak self] in
                var roots: [URL] = []
                if let self {
                    for f in self.config.vaultFolders { roots.append(URL(fileURLWithPath: f)) }
                    for p in self.panes.values {
                        if let doc = p as? DocumentNode { roots.append(doc.url.deletingLastPathComponent()) }
                        if let sh = p as? ShaderNode { roots.append(sh.url.deletingLastPathComponent()) }
                        if let web = p as? WebNode, let fu = web.fileURL {
                            let dir = fu.deletingLastPathComponent()
                            roots.append(dir)
                            if dir.lastPathComponent == "examples" {
                                roots.append(dir.deletingLastPathComponent())
                            }
                        }
                    }
                }
                return roots
            },
            paletteProvider: { [weak self] in
                self?.activePalette ?? KramaConfig().theme.palette(terminal: KramaConfig().terminal, darkMode: true)
            }
        )
        var autoNamedBase = baseName
        node.onFocus = { [weak self] in
            if self?.focused != id { self?.focused = id }
        }
        node.onDropFiles = { [weak self] urls, windowPoint in
            self?.handleDroppedFileURLs(urls, atWindowPoint: windowPoint) ?? false
        }
        node.onParamsChanged = { [weak self] in
            self?.needsPresent = true
            self?.onPatchbayChanged?()
        }
        node.onTextureUpdated = { [weak self] in
            self?.needsPresent = true
            if self?.patchbayState.activeLens == .patchbay {
                self?.onPatchbayChanged?()
            }
        }
        node.onURLChanged = { [weak self] nextURL in
            guard let self else { return }
            try? self.graph.setParam(id, "url", .string(nextURL))
            if let fu = URL(string: nextURL), fu.isFileURL {
                try? self.graph.setParam(id, "file", .string(fu.path))
            }
            let nextHostOrName: String? = {
                guard let u = URL(string: nextURL) else { return nil }
                if u.isFileURL { return u.lastPathComponent }
                if let host = u.host, !host.isEmpty { return host }
                return nil
            }()
            if let nextLabel = nextHostOrName,
               let currentName = self.graph.snapshot.nodes[id]?.name,
               currentName == autoNamedBase || currentName.hasPrefix(autoNamedBase + " ") {
                if nextLabel != currentName {
                    let uniqueNext = self.graph.snapshot.uniqueName(nextLabel)
                    _ = try? self.rename(currentName, to: uniqueNext)
                    autoNamedBase = self.graph.snapshot.nodes[id]?.name ?? uniqueNext
                }
            }
            self.liveThumbs.removeNode(id)
            self.syncWebTextureCapture()
            self.needsPresent = true
            self.onPatchbayChanged?()
        }
        node.onOpenPopup = { [weak self] popupURL in
            _ = try? self?.openWeb(target: popupURL)
        }
        node.onShaderExtracted = { [weak self] title, code in
            _ = try? self?.promptSaveExtractedShader(suggestedTitle: title, code: code)
        }
        node.onSignalEmitted = { [weak self] channel, val in
            guard let self else { return }
            self.signalEngine.setExternalOutput(val, for: id)
            let nodeName = self.graph.snapshot.nodes[id]?.name ?? record.name
            self.signalHistory.record(val, for: "sig:\(nodeName)")
            self.signalHistory.record(val, for: "web:\(nodeName):\(channel)")
            self.emit("web_signal", ["node": .string(nodeName), "channel": .string(channel), "value": .number(val)])
            self.needsPresent = true
        }
        node.onDataEmitted = { [weak self] channel, payload in
            guard let self else { return }
            let nodeName = self.graph.snapshot.nodes[id]?.name ?? record.name
            self.emit("web_data", ["node": .string(nodeName), "channel": .string(channel), "payload": payload])
            self.deliverBusToWebNodes(address: "/web/\(nodeName)/\(channel)", value: payload)
        }

        addSubview(node.paneView)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
            syncWebTextureCapture()
            syncWorkbenchEditorVisibility()
        } catch {
            node.paneView.removeFromSuperview()
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    func webShowing(_ url: URL) -> WebNode? {
        let std = url.standardizedFileURL
        return panes.values.lazy.compactMap { $0 as? WebNode }.first { $0.fileURL?.standardizedFileURL == std }
    }

    func reloadWebNodes(for savedURL: URL) {
        let std = savedURL.standardizedFileURL
        let folder = std.deletingLastPathComponent()
        for case let web as WebNode in panes.values {
            guard let webURL = web.fileURL?.standardizedFileURL else { continue }
            if webURL == std || webURL.deletingLastPathComponent() == folder {
                web.reload()
            }
        }
    }

    func syncWebTextureCapture() {
        let liveOutputIDs = Set(outputSourceIDs())
        for (id, node) in panes {
            guard let web = node as? WebNode else { continue }
            let wiredOut = graph.snapshot.wires.contains { $0.from == id && $0.fromPort == "out" }
            let active = wiredOut || liveOutputIDs.contains(id) || syphonPublishers[id] != nil
            web.setTextureCaptureEnabled(active)
        }
    }

    func deliverBusToWebNodes(address: String, value: JSONValue) {
        for case let web as WebNode in panes.values {
            web.deliverBusIfSubscribed(address: address, value: value)
        }
    }

    @discardableResult
    func promptSaveExtractedShader(suggestedTitle: String, code: String) throws -> String? {
        guard !isSavePanelOpen else { return nil }
        isSavePanelOpen = true
        defer { isSavePanelOpen = false }
        let looksShadertoy = code.contains("mainImage")
        var cleanName = suggestedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty { cleanName = looksShadertoy ? "web-shader.glsl" : "web-shader.fs" }
        if looksShadertoy && cleanName.hasSuffix(".fs") {
            cleanName = String(cleanName.dropLast(3)) + ".glsl"
        } else if !cleanName.hasSuffix(".fs") && !cleanName.hasSuffix(".glsl") && !cleanName.hasSuffix(".metal") {
            cleanName += looksShadertoy ? ".glsl" : ".fs"
        }
        let panel = NSSavePanel()
        panel.title = "Save Extracted Shader"
        panel.message = "Choose where to save the extracted shader (.glsl for Shadertoy, .fs for ISF, or .metal)"
        panel.nameFieldStringValue = cleanName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return nil }
        let ext = chosenURL.pathExtension.lowercased()
        let body: String
        if ext == "fs" && !code.contains("/*{") && code.contains("mainImage") {
            body = """
            /*{
              "DESCRIPTION": "Extracted from KramaWeb",
              "CATEGORIES": ["Generator"],
              "INPUTS": []
            }*/

            \(code)

            void main() {
                vec4 fragColor = vec4(0.0);
                mainImage(fragColor, isf_FragNormCoord * RENDERSIZE);
                gl_FragColor = fragColor;
            }
            """
        } else {
            body = code
        }
        try body.write(to: chosenURL, atomically: true, encoding: .utf8)
        do {
            let name = try preview(path: chosenURL.path)
            _ = try? openCode(path: chosenURL.path)
            return name
        } catch {
            showModeNotice = (error as? CommandError)?.message ?? "\(error)"
            _ = try? openCode(path: chosenURL.path)
            needsPresent = true
            return nil
        }
    }

    @discardableResult
    func openExtractedShader(title: String, code: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-shaders", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var cleanName = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty { cleanName = "web-shader.fs" }
        if !cleanName.hasSuffix(".fs") && !cleanName.hasSuffix(".glsl") && !cleanName.hasSuffix(".metal") {
            cleanName += ".fs"
        }
        var url = dir.appendingPathComponent(cleanName)
        var idx = 1
        while FileManager.default.fileExists(atPath: url.path) {
            idx += 1
            let stem = (cleanName as NSString).deletingPathExtension
            let ext = (cleanName as NSString).pathExtension
            url = dir.appendingPathComponent("\(stem)_\(idx).\(ext)")
        }
        let body: String
        if !code.contains("/*{") && code.contains("mainImage") {
            body = """
            /*{
              "DESCRIPTION": "Extracted from KramaWeb",
              "CATEGORIES": ["Generator"],
              "INPUTS": []
            }*/

            \(code)

            void main() {
                vec4 fragColor = vec4(0.0);
                mainImage(fragColor, isf_FragNormCoord * RENDERSIZE);
                gl_FragColor = fragColor;
            }
            """
        } else {
            body = code
        }
        try body.write(to: url, atomically: true, encoding: .utf8)
        let name = try preview(path: url.path)
        _ = try? openCode(path: url.path)
        return name
    }

    /// `krm syphon in <server>`: create a `SyphonInNode` receiving frames from a Syphon server.
    func openSyphonIn(server: String) throws -> String {
        let title = server.isEmpty ? "syphon" : server
        let record = NodeRecord(name: graph.snapshot.uniqueName("syphon-in:\(title)"), kind: "syphon-in",
                                outputs: [Port("out", .texture)], params: ["server": .string(server)])
        let id = try graph.add(record)
        let node = SyphonInNode(id: id, serverName: server, context: context)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm syphon out`: create a `SyphonOutNode` publishing its wired `"in"` texture.
    func openSyphonOut(serverName: String) throws -> String {
        let label = serverName.isEmpty ? config.syphonServerPrefix : serverName
        let record = NodeRecord(name: graph.snapshot.uniqueName("syphon-out:\(label)"), kind: "syphon-out",
                                inputs: [Port("in", .texture)], outputs: [Port("out", .texture)],
                                params: ["server": .string(label)])
        let id = try graph.add(record)
        let node = SyphonOutNode(id: id, serverName: label, context: context)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm capture <target>`: create a `LiveAppNode` capturing a live macOS window via ScreenCaptureKit.
    func captureWindow(target: String) throws -> String {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CommandError("specify a window name, pid:<id>, or app:<name>") }
        let matched = LiveAppNode.matchWindow(trimmed, in: LiveAppNode.listWindows())
        let display = matched.map { $0.title.isEmpty ? $0.appName : $0.title } ?? trimmed
        let record = NodeRecord(name: graph.snapshot.uniqueName("app:\(display)"), kind: "app",
                                outputs: [Port("out", .texture)], params: ["target": .string(trimmed)])
        let id = try graph.add(record)
        let node = LiveAppNode(id: id, target: trimmed, fps: Double(config.captureFPS),
                               showCursor: config.captureShowCursor, context: context)
        do {
            try placeVisualNode(node, record: record, id: id)
            try? graph.setParam(id, "fit", .string(config.defaultMediaFit))
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm camera [open]`: create a live MacBook / Continuity / USB `CameraInNode` (`AVCaptureSession` -> zero-copy Metal).
    func openCameraIn(device: String = "Auto", name requestedName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot open Camera In while Show Mode is active")
        }
        let dev = device.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (requestedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? requestedName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "camera"
        let record = NodeRecord(
            name: graph.snapshot.uniqueName(label),
            kind: "camera-in",
            outputs: [Port("out", .texture)],
            params: ["device": .string(dev.isEmpty ? "Auto" : dev)]
        )
        let id = try graph.add(record)
        let node = CameraInNode(id: id, device: dev.isEmpty ? "Auto" : dev, context: context)
        do {
            try placeVisualNode(node, record: record, id: id)
        } catch {
            node.stop()
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm ndi in <source>`: create an `NDIInNode` receiving from an NDI or local loopback stream.
    func openNDIIn(source: String) throws -> String {
        let title = source.isEmpty ? "ndi" : source
        let record = NodeRecord(name: graph.snapshot.uniqueName("ndi-in:\(title)"), kind: "ndi-in",
                                outputs: [Port("out", .texture)], params: ["source": .string(source)])
        let id = try graph.add(record)
        let node = NDIInNode(id: id, sourceName: source, context: context)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm ndi out <name>`: create an `NDIOutNode` publishing its wired `"in"` texture.
    func openNDIOut(streamName: String) throws -> String {
        let label = streamName.isEmpty ? config.syphonServerPrefix : streamName
        let record = NodeRecord(name: graph.snapshot.uniqueName("ndi-out:\(label)"), kind: "ndi-out",
                                inputs: [Port("in", .texture)], outputs: [Port("out", .texture)],
                                params: ["stream": .string(label)])
        let id = try graph.add(record)
        let node = NDIOutNode(id: id, streamName: label, context: context)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm mix [layers]`: create a multi-layer `MixNode` pane with blend modes & crossfade.
    func openMix(layers: Int? = nil, targetName: String? = nil) throws -> String {
        let count = layers ?? config.mixDefaultLayers
        let baseName = targetName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (baseName?.isEmpty == false) ? baseName! : "mix"
        let node = try MixNode(id: NodeID(), context: context, layerCount: count)
        let record = NodeRecord(name: graph.snapshot.uniqueName(label), kind: "mix",
                                inputs: node.expectedInputPorts, outputs: [Port("out", .texture)])
        let mix = try MixNode(id: record.id, context: context, layerCount: count)
        mix.crossfaderCurve = config.mixCrossfaderCurve
        if let blend = KramaCore.BlendMode(rawValue: config.mixDefaultBlend), blend != .normal {
            for i in mix.layerConfigs.indices { mix.layerConfigs[i].blend = blend }
        }
        let id = try graph.add(record)
        do {
            try placeVisualNode(mix, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm clip <path>`: create a playable `ClipNode` pane with beat-sync, quantization & autopilot.
    func openClip(path: String, muted: Bool? = nil) throws -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw CommandError("cannot read \(url.path)")
        }
        let record = NodeRecord(name: graph.snapshot.uniqueName("clip:" + url.lastPathComponent), kind: "clip",
                                outputs: [Port("out", .texture)], params: ["file": .string(url.path)])
        let id = try graph.add(record)
        do {
            let clip = try ClipNode(id: id, url: url, context: context, muted: muted ?? config.mutePreviewsByDefault)
            if !config.videoLoopByDefault {
                clip.setParam("loop", .bool(false))
            }
            clip.onEnded = { [weak self] in
                self?.emit("clip_ended", ["node": .string(record.name)])
            }
            do {
                try placeVisualNode(clip, record: record, id: id, autoPublish: false)
                try? graph.setParam(id, "fit", .string(config.defaultMediaFit))
            } catch {
                clip.stop()
                throw error
            }
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }


    /// `krm monitor [name]`: create a universal pass-through Monitor / Probe node accepting any wire type.
    func openMonitor(targetName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot add nodes while Show Mode is active")
        }
        let rawName = targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = rawName.isEmpty ? "monitor" : rawName
        let unique = graph.snapshot.uniqueName(label)
        let record = NodeRecord(
            name: unique,
            kind: "monitor",
            inputs: [Port("in", .data, anyType: true)],
            outputs: [Port("out", .data, anyType: true)]
        )
        let id = try graph.add(record)
        let node = MonitorNode(id: id, context: context)
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        patchbayState.logCommand("krm node add monitor \(unique)")
        onPatchbayChanged?()
        return unique
    }

    /// Captures a downsampled upright `CGImage` from any `MTLTexture` for Local AI VLM prompts.
    func captureTextureThumbnailCGImage(_ tex: MTLTexture, maxDimension: Int = 512) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ci = CIImage(mtlTexture: tex, options: [.colorSpace: cs]) else { return nil }
        let w = CGFloat(tex.width), h = CGFloat(tex.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(w, h))
        let upright = ci.transformed(by: CGAffineTransform(scaleX: scale, y: -scale).translatedBy(x: 0, y: -h))
        let ciCtx = CIContext(mtlDevice: context.device)
        return ciCtx.createCGImage(upright, from: CGRect(x: 0, y: 0, width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded())))
    }

    /// Phase 12.1 `MLXNode`: on-device Apple Silicon segmentation, saliency, upscale, and local MLX VLM captioning.
    func openMLX(mode: String? = nil, targetName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot add nodes while Show Mode is active")
        }
        let rawName = targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let unique = graph.snapshot.uniqueName(rawName.isEmpty ? "mlx" : rawName)
        let record = NodeRecord(
            name: unique,
            kind: "mlx",
            inputs: [Port("in", .texture)],
            outputs: [Port("out", .texture), Port("mask", .texture), Port("data", .data), Port("signal", .signal)]
        )
        let id = try graph.add(record)
        let node = MLXNode(id: id, context: context)
        if let mode, MLXNode.modes.contains(mode) { node.mode = mode }
        node.resolveAIConfig = { [weak self] in
            guard let self else { return ("auto", "", "auto", 384) }
            return (self.config.localAIEndpoint, self.config.localAIAPIKey, self.config.localAIModel, self.config.localAIMaxTokens)
        }
        node.resolveStyleContext = { [weak self] in
            guard let self else { return LocalAIStyleContext() }
            let sel = self.selectedMoodboardIDsProvider?() ?? []
            return LocalAIStyleContext.fromMoodboard(self.moodboard, selectedIDs: sel)
        }
        node.onStateChanged = { [weak self] in
            self?.needsPresent = true
            self?.onPatchbayChanged?()
            self?.onAIStateChanged?()
        }
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        patchbayState.logCommand("krm node add mlx \(unique)")
        onPatchbayChanged?()
        return unique
    }

    /// Phase 12.1 `VisionPoseNode`: real-time Apple Silicon Hand, Body Pose & Face Landmarks.
    func openVisionPose(mode: String? = nil, targetName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot add nodes while Show Mode is active")
        }
        let rawName = targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let unique = graph.snapshot.uniqueName(rawName.isEmpty ? "vision-pose" : rawName)
        let record = NodeRecord(
            name: unique,
            kind: "vision-pose",
            inputs: [Port("in", .texture)],
            outputs: [Port("out", .texture)] + VisionPoseNode.outputSignalPortNames.map { Port($0, .signal) }
        )
        let id = try graph.add(record)
        let node = VisionPoseNode(id: id, context: context)
        if let mode, VisionPoseNode.modes.contains(mode) { node.trackingMode = mode }
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        patchbayState.logCommand("krm node add vision-pose \(unique)")
        onPatchbayChanged?()
        return unique
    }

    /// Phase 12.1 & 12.2 `AgentNode`: triggered local AI node with Role Profiles & Moodboard AI Style Context.
    func openAgentNode(role: String? = nil, prompt: String? = nil, targetName: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot add nodes while Show Mode is active")
        }
        let rawName = targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let unique = graph.snapshot.uniqueName(rawName.isEmpty ? "agent" : rawName)
        let record = NodeRecord(
            name: unique,
            kind: "agent",
            inputs: [Port("trigger", .signal), Port("in", .texture, anyType: true), Port("data", .data)],
            outputs: [Port("out", .texture), Port("data", .data), Port("signal", .signal)]
        )
        let id = try graph.add(record)
        let node = AgentNode(id: id, context: context)
        if let role, AgentNode.roleNames.contains(role) { node.roleName = role }
        if let prompt, !prompt.isEmpty { node.promptText = prompt }
        node.resolveAIConfig = { [weak self] in
            guard let self else { return ("auto", "", "auto", 384) }
            return (self.config.localAIEndpoint, self.config.localAIAPIKey, self.config.localAIModel, self.config.localAIMaxTokens)
        }
        node.resolveStyleContext = { [weak self] groupFilter in
            guard let self else { return LocalAIStyleContext() }
            let sel = self.selectedMoodboardIDsProvider?() ?? []
            return LocalAIStyleContext.fromMoodboard(
                self.moodboard,
                selectedIDs: sel,
                groupFilter: groupFilter.isEmpty ? nil : groupFilter
            )
        }
        node.resolveStudioContext = { [weak self] in
            guard let self else { return AgentNode.StudioContext() }
            return self.buildStudioContext(forAgentID: id)
        }
        node.onExecuteActions = { [weak self] actions, preferredShaderPath in
            guard let self, let handler = self.onExecuteAIStudioActions else {
                return AgentNode.ActionExecutionReport()
            }
            return await handler(actions, preferredShaderPath)
        }
        node.onPostBoardNote = { [weak self] title, text in
            guard let self else { return }
            _ = self.moodboard.addNote(title: title, text: text)
            self.onMoodboardMutated?()
        }
        node.onStateChanged = { [weak self] in
            self?.needsPresent = true
            self?.onPatchbayChanged?()
            self?.onAIStateChanged?()
        }
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        patchbayState.logCommand("krm node add agent \(unique)")
        onPatchbayChanged?()
        return unique
    }

    /// Builds a complete live schema of the active Krama Studio graph (every node's exact ports,
    /// full parameter names/values/ranges/choices, live wires, active Bus patches, and live safe
    /// `CommandRegistry` catalog) plus any wired/focused shader source & compile errors.
    func buildStudioContext(forAgentID agentID: NodeID) -> AgentNode.StudioContext {
        let snap = graph.snapshot
        var nodeLines: [String] = []
        for id in allPanes.prefix(32) {
            guard let rec = snap.nodes[id] else { continue }
            let inPorts = rec.inputs.map { "\($0.name):\($0.anyType ? "any" : $0.type.rawValue)" }.joined(separator: ",")
            let outPorts = rec.outputs.map { "\($0.name):\($0.anyType ? "any" : $0.type.rawValue)" }.joined(separator: ",")
            var paramEntries: [String] = []
            if let pane = panes[id] {
                for spec in pane.paramSpecs where spec.name != "run_now" && spec.name != "apply_last" {
                    let cur: String = {
                        guard let val = pane.paramValue(spec.name) else { return "?" }
                        switch val {
                        case .float(let f): return String(format: "%.2f", f)
                        case .int(let i): return "\(i)"
                        case .bool(let b): return b ? "true" : "false"
                        case .string(let str): return "\"\(String(str.prefix(24)))\""
                        }
                    }()
                    let meta: String = {
                        switch spec.kind {
                        case .number(let r): return String(format: "[%.2g..%.2g]", r.lowerBound, r.upperBound)
                        case .choice(let opts): return "[\(opts.prefix(8).joined(separator: "|"))]"
                        case .bool: return "[bool]"
                        case .text: return "[text]"
                        case .color: return "[#hex]"
                        }
                    }()
                    paramEntries.append("\(spec.name)=\(cur)\(meta)")
                }
            }
            let portsStr = "in[\(inPorts)] out[\(outPorts)]"
            let pStr = paramEntries.isEmpty ? "" : "\n    params: \(paramEntries.joined(separator: ", "))"
            nodeLines.append("- \(rec.name) [\(rec.kind)] \(portsStr)\(pStr)")
        }
        var wireLines: [String] = []
        for w in snap.wires.prefix(32) {
            if let f = snap.nodes[w.from]?.name, let t = snap.nodes[w.to]?.name {
                wireLines.append("  \(f):\(w.fromPort) -> \(t):\(w.toPort)")
            }
        }
        var patchLines: [String] = []
        for p in patches.patches.prefix(20) {
            patchLines.append("  \(p.source) -> \(p.target)")
        }
        var summary = "Nodes:\n" + (nodeLines.isEmpty ? "(none)" : nodeLines.joined(separator: "\n"))
        if !wireLines.isEmpty { summary += "\nWires:\n" + wireLines.joined(separator: "\n") }
        if !patchLines.isEmpty { summary += "\nBus Patches:\n" + patchLines.joined(separator: "\n") }
        summary += String(format: "\nTransport: playing=%@, tempo=%.1f BPM, cues=%d, timeline_tracks=%d, moodboard_items=%d",
                          masterClock.isPlaying ? "true" : "false", masterClock.bpm, cueStack.cues.count, timeline.tracks.count, moodboard.items.count)

        // Identify the primary node wired into `agentID:in` (or `agentID:data` / `agentID:trigger`)
        // so implicit prompts like "make it faster / red / add blur" automatically act on the wired target!
        let primaryWire = snap.wires.first(where: { $0.to == agentID && $0.toPort == "in" })
            ?? snap.wires.first(where: { $0.to == agentID && $0.toPort == "data" })
            ?? snap.wires.first(where: { $0.to == agentID && $0.toPort == "trigger" })
        var wiredTargetName: String?
        var wiredTargetSummary: String?
        if let pw = primaryWire, let rec = snap.nodes[pw.from] {
            wiredTargetName = rec.name
            let inPorts = rec.inputs.map { "\($0.name):\($0.anyType ? "any" : $0.type.rawValue)" }.joined(separator: ",")
            let outPorts = rec.outputs.map { "\($0.name):\($0.anyType ? "any" : $0.type.rawValue)" }.joined(separator: ",")
            var paramsDesc: [String] = []
            if let pane = panes[pw.from] {
                for spec in pane.paramSpecs where spec.name != "run_now" && spec.name != "apply_last" {
                    let cur: String = {
                        guard let val = pane.paramValue(spec.name) else { return "?" }
                        switch val {
                        case .float(let f): return String(format: "%.2f", f)
                        case .int(let i): return "\(i)"
                        case .bool(let b): return b ? "true" : "false"
                        case .string(let str): return "\"\(String(str.prefix(24)))\""
                        }
                    }()
                    let meta: String = {
                        switch spec.kind {
                        case .number(let r): return String(format: "[%.2g..%.2g]", r.lowerBound, r.upperBound)
                        case .choice(let opts): return "[\(opts.prefix(10).joined(separator: "|"))]"
                        case .bool: return "[bool]"
                        case .text: return "[text]"
                        case .color: return "[#hex]"
                        }
                    }()
                    paramsDesc.append("\(spec.name)=\(cur)\(meta)")
                }
            }
            wiredTargetSummary = "Node `\(rec.name)` (kind: `\(rec.kind)`, wired via \(rec.name):\(pw.fromPort) -> agent:\(pw.toPort))\n  inputs: [\(inPorts)]  outputs: [\(outPorts)]"
                + (paramsDesc.isEmpty ? "" : "\n  params: \(paramsDesc.joined(separator: ", "))")
        }

        // Check if a ShaderNode is wired directly into `agentID:in` (or focused on canvas) for live code editing.
        var wiredShaderName: String?
        var wiredShaderPath: String?
        var wiredShaderSource: String?
        var wiredShaderError: String?

        let targetShaderID: NodeID? = snap.wires
            .first(where: { $0.to == agentID && $0.toPort == "in" && panes[$0.from] is ShaderNode })?.from
            ?? (focused.flatMap { panes[$0] is ShaderNode ? $0 : nil })
        if let sid = targetShaderID, let shader = panes[sid] as? ShaderNode {
            wiredShaderName = snap.nodes[sid]?.name ?? shader.url.lastPathComponent
            wiredShaderPath = shader.url.path
            wiredShaderSource = try? String(contentsOf: shader.url, encoding: .utf8)
            wiredShaderError = shader.errorText
        }

        return AgentNode.StudioContext(
            summary: summary,
            commandCatalog: commandCatalogProvider?() ?? "",
            wiredTargetName: wiredTargetName,
            wiredTargetSummary: wiredTargetSummary,
            wiredShaderName: wiredShaderName,
            wiredShaderPath: wiredShaderPath,
            wiredShaderSource: wiredShaderSource,
            wiredShaderError: wiredShaderError
        )
    }

}
