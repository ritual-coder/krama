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
    // MARK: Undo of settings (KRAMA_SPEC.md section 6.7)


    /// Edit > Undo (Cmd+Z), `krm undo`: put back the settings of the last step. Returns
    /// what was undone.
    @discardableResult
    func undoSettings() throws -> String {
        guard let step = settingsUndo.undo() else { throw CommandError("nothing to undo") }
        return replay(step.reversed().map { ($0.node, $0.setting, $0.old) }, verb: "undid")
    }

    /// Edit > Redo (Shift+Cmd+Z), `krm redo`.
    @discardableResult
    func redoSettings() throws -> String {
        guard let step = settingsUndo.redo() else { throw CommandError("nothing to redo") }
        return replay(step.map { ($0.node, $0.setting, $0.new) }, verb: "redid")
    }

    /// `krm revert [steps]`: undo one or more recent setting steps at once.
    @discardableResult
    func revertSettings(steps: Int = 1) throws -> String {
        let changes = settingsUndo.revert(steps: steps)
        guard !changes.isEmpty else { throw CommandError("nothing to revert") }
        return replay(changes.map { ($0.node, $0.setting, $0.old) }, verb: "reverted")
    }

    /// Selected pane's settings formatted for the `Cmd+K` Command Palette.
    func paletteSettings() -> [(nodeName: String, setting: String, value: String)] {
        guard let id = focused, let name = nodeName(id) else { return [] }
        return paramSpecs(id).map { spec in
            let current: String
            switch paramValue(id, spec.name) {
            case .float(let v)?: current = String(format: "%.3g", v)
            case .int(let i)?: current = String(i)
            case .bool(let b)?: current = b ? "true" : "false"
            case .string(let s)?: current = s
            case nil: current = ""
            }
            return (name, spec.name, current)
        }
    }

    func replay(_ changes: [(NodeID, String, ParamValue)], verb: String) -> String {
        var done: [String] = []
        for (id, setting, value) in changes where panes[id] != nil {  // a closed pane's changes are skipped
            try? apply(value, to: setting, of: id, recordUndo: false)
            if let name = graph.snapshot.nodes[id]?.name { done.append("\(name).\(setting)") }
        }
        onSelectionChange?()  // the inspector shows it at once
        return done.isEmpty ? "\(verb) a change to a pane that is closed" : "\(verb) " + done.joined(separator: ", ")
    }


    func resetSelectedParam(_ param: String) {
        guard let id = focused else { return }
        guard let value = (isNodeOwnedParam(id, param)
                ? ((panes[id] as? ShaderNode)?.defaultValue(param)
                    ?? (panes[id] as? DefaultValueProviding)?.defaultValue(param))
                : nil)
            ?? ParamSpec.drawingDefaults[param]
            ?? (panes[id] as? ShaderNode)?.defaultValue(param)
            ?? (panes[id] as? DefaultValueProviding)?.defaultValue(param)
            ?? startValues[id]?[param] else { return }
        try? apply(value, to: param, of: id)
    }

    @objc func undo(_ sender: Any?) { _ = try? undoSettings() }
    @objc func redo(_ sender: Any?) { _ = try? redoSettings() }
    @objc func editFocusedShaderCode(_ sender: Any?) { guard let file = focusedEditableFile else { return }; _ = try? openCode(path: file) }
    @objc func soloFocusedPane(_ sender: Any?) { guard let focused else { return }; try? toggleSolo(focused) }
    @objc func minimizeFocusedPane(_ sender: Any?) { guard let focused else { return }; try? setMinimized(focused, !isMinimized(focused)) }

    /// The graph node's inputs follow the shader's current image inputs (they change when
    /// the file is edited); wires into inputs that are gone are dropped.
    func syncInputs(_ id: NodeID, _ shader: ShaderNode) throws {
        let ports = shader.imageInputs.map { Port($0, .texture) }
        if graph.snapshot.nodes[id]?.inputs != ports { try graph.setInputs(id, ports) }
    }

    /// `krm connect`: connect any compatible output port (`.data`, `.geometry`, or `.texture` including `node:port` AOVs)
    /// to an input port of another node. `input` may be left out when there is only one matching input.
    func connect(_ fromName: String, to toName: String, input: String?) throws -> JSONValue {
        if showModeState.isActive {
            throw CommandError("graph connections are locked while Show Mode is active")
        }
        // Support explicit `node:port` syntax (e.g. `render3d:depth`, `mat3d:mat`, `cam3d:cam`)
        let from: NodeID
        let explicitFromPort: String?
        if let direct = try? node(named: fromName) {
            from = direct
            explicitFromPort = nil
        } else if let colon = fromName.lastIndex(of: ":") {
            let base = String(fromName[..<colon])
            let port = String(fromName[fromName.index(after: colon)...])
            from = try node(named: base)
            explicitFromPort = port.isEmpty ? nil : port
        } else {
            from = try node(named: fromName)
            explicitFromPort = nil
        }
        let to = try node(named: toName)
        let sourceName = graph.snapshot.nodes[from]?.name ?? fromName
        let target = graph.snapshot.nodes[to]?.name ?? toName
        guard from != to else { throw CommandError("\(target) cannot feed its own input") }

        if let shader = panes[to] as? ShaderNode {
            try syncInputs(to, shader)
        }
        let fromOutputs = graph.snapshot.nodes[from]?.outputs ?? []
        let toInputs = graph.snapshot.nodes[to]?.inputs ?? []

        // Helper to execute a graph connection & log
        func finishWire(fromPort: String, toPort: String) throws -> JSONValue {
            do { try graph.connect(from, fromPort, to: to, toPort) } catch GraphError.wouldCreateCycle {
                throw CommandError("that would make a loop: \(target) already feeds \(sourceName)")
            } catch GraphError.unknownPort {
                throw CommandError("\(sourceName) has no output '\(fromPort)' or \(target) has no input '\(toPort)'")
            } catch {
                throw CommandError("\(error)")
            }
            patchbayState.logCommand("krm connect \(fromPort == "out" ? sourceName : "\(sourceName):\(fromPort)") \(target) \(toPort)")
            syncWebTextureCapture()
            needsPresent = true
            return .string("\(sourceName):\(fromPort) -> \(target):\(toPort)")
        }

        // 1. If explicit fromPort (`node:port`) was given, match strictly by that output port's type (or polymorphic `anyType`)
        if let explicitFromPort, let outPort = fromOutputs.first(where: { $0.name == explicitFromPort }) {
            let compatible = toInputs.filter { $0.type == outPort.type || $0.anyType || outPort.anyType }.map(\.name)
            guard !compatible.isEmpty else {
                throw CommandError("\(target) has no \(outPort.type.rawValue) inputs")
            }
            guard let toPort = input ?? (compatible.count == 1 ? compatible[0] : nil) else {
                throw CommandError("\(target) has several \(outPort.type.rawValue) inputs (\(compatible.joined(separator: ", "))); name one")
            }
            guard compatible.contains(toPort) else {
                throw CommandError("\(target) has no \(outPort.type.rawValue) input '\(toPort)'. It has: \(compatible.joined(separator: ", "))")
            }
            return try finishWire(fromPort: explicitFromPort, toPort: toPort)
        }

        // 2. If `input` was explicitly named, resolve by that destination port's type (.data, .geometry, .texture, or polymorphic `anyType`)
        if let input, let destPort = toInputs.first(where: { $0.name == input }) {
            let preferredOut: String?
            if destPort.anyType {
                preferredOut = fromOutputs.first(where: { $0.name == "out" })?.name ?? fromOutputs.first?.name
            } else {
                preferredOut = switch destPort.type {
                case .data:
                    if destPort.name == "material", fromOutputs.contains(where: { $0.name == "mat" && $0.type == .data }) { "mat" }
                    else if destPort.name == "camera", fromOutputs.contains(where: { $0.name == "cam" && $0.type == .data }) { "cam" }
                    else { fromOutputs.first(where: { $0.type == .data || $0.anyType })?.name }
                case .geometry:
                    fromOutputs.first(where: { $0.type == .geometry || $0.anyType })?.name
                case .texture:
                    fromOutputs.first(where: { $0.name == "out" && ($0.type == .texture || $0.anyType) })?.name
                        ?? fromOutputs.first(where: { $0.type == .texture || $0.anyType })?.name
                case .signal:
                    fromOutputs.first(where: { $0.type == .signal || $0.anyType })?.name
                }
            }
            guard let outName = preferredOut else {
                throw CommandError("\(sourceName) has no \(destPort.type.rawValue) output for \(target).\(input)")
            }
            return try finishWire(fromPort: outName, toPort: destPort.name)
        }

        // 2b. Universal polymorphic destination (e.g. `MonitorNode:in`) accepts any primary output port.
        if let polyIn = toInputs.first(where: { $0.anyType }),
           let primaryOut = fromOutputs.first(where: { $0.name == "out" }) ?? fromOutputs.first {
            return try finishWire(fromPort: primaryOut.name, toPort: polyIn.name)
        }

        // 2c. Universal polymorphic source (e.g. `MonitorNode:out`) connects to any single/primary destination input.
        if let polyOut = fromOutputs.first(where: { $0.anyType }) {
            if let destIn = toInputs.first(where: { $0.name == "in" }) ?? (toInputs.count == 1 ? toInputs.first : nil) {
                return try finishWire(fromPort: polyOut.name, toPort: destIn.name)
            }
        }

        // 3. Auto-match when `input` is omitted: prefer `.data` (mat->material, cam->camera), then `.geometry`, then `.texture`
        let dataOuts = fromOutputs.filter { $0.type == .data }
        let dataIns = toInputs.filter { $0.type == .data }
        if !dataOuts.isEmpty && !dataIns.isEmpty {
            if dataOuts.contains(where: { $0.name == "mat" }) && dataIns.contains(where: { $0.name == "material" }) {
                return try finishWire(fromPort: "mat", toPort: "material")
            }
            if dataOuts.contains(where: { $0.name == "cam" }) && dataIns.contains(where: { $0.name == "camera" }) {
                return try finishWire(fromPort: "cam", toPort: "camera")
            }
            if dataIns.count == 1 {
                return try finishWire(fromPort: dataOuts[0].name, toPort: dataIns[0].name)
            }
        }

        let geoInputs = toInputs.filter { $0.type == .geometry }.map(\.name)
        let hasGeoOut = fromOutputs.contains(where: { $0.name == "geo" && $0.type == .geometry })
        if hasGeoOut, !geoInputs.isEmpty, (input == nil || geoInputs.contains(input!)) {
            return try finishWire(fromPort: "geo", toPort: input ?? geoInputs[0])
        }

        let texInputs = toInputs.filter { $0.type == .texture }.map(\.name)
        guard !texInputs.isEmpty else {
            let allIn = toInputs.map { "\($0.name) (\($0.type.rawValue))" }
            if allIn.isEmpty {
                throw CommandError("\(target) has no inputs")
            }
            throw CommandError("\(target) has no image inputs. Available inputs: \(allIn.joined(separator: ", "))")
        }
        guard let port = input ?? (texInputs.count == 1 ? texInputs[0] : nil) else {
            throw CommandError("\(target) has several image inputs (\(texInputs.joined(separator: ", "))); name one: krm connect \(fromName) \(toName) <input>")
        }
        guard texInputs.contains(port) else {
            let allIn = toInputs.map(\.name)
            throw CommandError("\(target) has no input '\(port)'. It has: \(allIn.joined(separator: ", "))")
        }
        return try finishWire(fromPort: "out", toPort: port)
    }

    /// `krm disconnect`: empty one image input of a node, or all of them.
    func disconnect(_ name: String, input: String?) throws {
        if showModeState.isActive {
            throw CommandError("graph connections are locked while Show Mode is active")
        }
        let id = try node(named: name)
        if let shader = panes[id] as? ShaderNode { try syncInputs(id, shader) }
        let ports = graph.snapshot.nodes[id]?.inputs.map(\.name) ?? []
        if let input, !ports.contains(input) {
            throw CommandError("\(graph.snapshot.nodes[id]?.name ?? name) has no input '\(input)'. It has: \(ports.isEmpty ? "none" : ports.joined(separator: ", "))")
        }
        for port in input.map({ [$0] }) ?? ports { graph.disconnect(id, port) }
        if let n = graph.snapshot.nodes[id]?.name {
            patchbayState.logCommand("krm disconnect \(n)" + (input.map { " \($0)" } ?? ""))
        }
        syncWebTextureCapture()
        needsPresent = true
    }

    /// Each input of a node and the name of the node wired into it ("" when none). A shader's
    /// inputs are read from its live file, which may have changed since its ports were set.
    ///
    /// shortcut: the graph's ports catch up with an edited file on the next connect, so a
    /// wire into an input the file dropped stays in the graph (unused) until then.
    func inputs(of id: NodeID) -> [(input: String, source: String)] {
        let snapshot = graph.snapshot
        let names = (panes[id] as? ShaderNode)?.imageInputs ?? snapshot.nodes[id]?.inputs.map(\.name) ?? []
        return names.map { name in
            let sources = snapshot.wires
                .filter { $0.to == id && $0.toPort == name }
                .compactMap { snapshot.nodes[$0.from]?.name }
                .sorted()
            return (name, sources.joined(separator: ", "))
        }
    }

    /// The selected pane as the inspector shows it, or nil when nothing is selected.
    /// `sources` are the other panes that can be wired into its inputs.
    func inspectorState() -> (name: String, kind: String, specs: [ParamSpec], values: [String: ParamValue],
                              inputs: [(input: String, source: String)], sources: [String])? {
        guard let id = focused, let record = graph.snapshot.nodes[id] else { return nil }
        let specs = paramSpecs(id)
        var values: [String: ParamValue] = [:]
        for spec in specs { values[spec.name] = paramValue(id, spec.name) }
        let sources = allPanes.filter { $0 != id }.compactMap { graph.snapshot.nodes[$0]?.name }
        // Shown as the file's ending (.png, .mov, .metal); nodes without a file show their kind.
        let kind = record.kind == "code" ? "Code" : Self.fileEnding(record) ?? record.kind.capitalized
        return (record.name, kind, specs, values, inputs(of: id), sources)
    }

    /// Change a setting of the selected pane (from the inspector; values come from its
    /// controls, so they are already in range).
    func setSelected(_ param: String, _ value: ParamValue) {
        guard let id = focused, paramSpecs(id).contains(where: { $0.name == param }) else { return }
        markTimelineManualOverride(nodeID: id, param: param)
        try? apply(value, to: param, of: id)
        if timeline.isRecording {
            recordLiveParameterGesture(nodeID: id, param: param, value: value)
        }
    }

    /// Change a setting of any named pane (used by the Control Surface and Presentation Mode).
    func setNodeParam(_ nodeName: String, _ param: String, _ value: ParamValue) {
        guard let id = try? node(named: nodeName),
              paramSpecs(id).contains(where: { $0.name == param }) else { return }
        markTimelineManualOverride(nodeID: id, param: param)
        try? apply(value, to: param, of: id)
        if timeline.isRecording {
            recordLiveParameterGesture(nodeID: id, param: param, value: value)
        }
    }

    /// Prevents active Timeline playback from snapping a parameter back while the user adjusts it
    /// in the Inspector before clicking the keyframe diamond.
    private func markTimelineManualOverride(nodeID: NodeID, param: String) {
        guard !timeline.tracks.isEmpty, let nodeName = graph.snapshot.nodes[nodeID]?.name else { return }
        let baseAddr = Bus.nodeAddress(nodeName, param)
        let prefix = baseAddr + "."
        for tr in timeline.tracks where tr.address == baseAddr || tr.address.hasPrefix(prefix) {
            timelineManualOverrides.insert(tr.address)
        }
    }

    /// Reset one parameter of any named pane back to its descriptor default.
    func resetNodeParam(_ nodeName: String, _ param: String) {
        guard let id = try? node(named: nodeName),
              let value = (isNodeOwnedParam(id, param)
                    ? ((panes[id] as? ShaderNode)?.defaultValue(param)
                        ?? (panes[id] as? DefaultValueProviding)?.defaultValue(param))
                    : nil)
                ?? ParamSpec.drawingDefaults[param]
                ?? (panes[id] as? ShaderNode)?.defaultValue(param)
                ?? (panes[id] as? DefaultValueProviding)?.defaultValue(param)
                ?? startValues[id]?[param] else { return }
        try? apply(value, to: param, of: id)
    }

    /// Snapshot all active performance panes' descriptors and modulation tags for Control Surface.
    func controlSurfaceSnapshots() -> (nodes: [ControlSurfaceState.NodeSnapshot], drives: [String: String]) {
        var nodes: [ControlSurfaceState.NodeSnapshot] = []
        var drives: [String: String] = [:]
        for id in allPanes {
            guard let record = graph.snapshot.nodes[id],
                  record.kind != "terminal", record.kind != "code" else { continue }
            let specs = paramSpecs(id)
            guard !specs.isEmpty else { continue }
            var values: [String: ParamValue] = [:]
            for spec in specs {
                if let v = paramValue(id, spec.name) { values[spec.name] = v }
            }
            let kind = Self.fileEnding(record) ?? record.kind.capitalized
            nodes.append(ControlSurfaceState.NodeSnapshot(
                name: record.name,
                kind: kind,
                specs: specs,
                values: values,
                isFocused: id == focused
            ))
            let (nodeDrives, _) = drivesAndSends(of: id)
            for (param, drive) in nodeDrives {
                drives["\(record.name)/\(param)"] = drive.source
            }
        }
        return (nodes, drives)
    }

    /// Inspector Randomize (`reset` false) or Reset (`reset` true) for the selected pane's
    /// built-in (`local` false) or own (`local` true) settings.
    func randomizeOrReset(local: Bool, reset: Bool, group: String? = nil) {
        guard let id = focused else { return }
        settingsUndo.beginGroup(); defer { settingsUndo.endGroup() }  // one Cmd+Z takes it all back
        for spec in paramSpecs(id) where spec.local == local && (group == nil || spec.group == group) {
            if !reset && spec.name == "publish_syphon" { continue }
            let value = reset ? ((isNodeOwnedParam(id, spec.name)
                    ? ((panes[id] as? ShaderNode)?.defaultValue(spec.name)
                        ?? (panes[id] as? DefaultValueProviding)?.defaultValue(spec.name))
                    : nil)
                ?? ParamSpec.drawingDefaults[spec.name]
                ?? (panes[id] as? ShaderNode)?.defaultValue(spec.name)
                ?? (panes[id] as? DefaultValueProviding)?.defaultValue(spec.name)
                ?? startValues[id]?[spec.name])
                              : spec.random()
            if let value { try? apply(value, to: spec.name, of: id) }
        }
    }

    func closePane(_ id: NodeID) {
        if showModeState.isActive {
            showModeNotice = "Show Mode locked — ⇧⌘↩ to unlock"
            return
        }
        guard panes[id] != nil else { return }
        let closedName = nameJSON(id)
        defer { if panes[id] == nil { emit("pane_closed", ["name": closedName]) } }  // not when an unsaved editor refused
        if let editor = editors[id] {
            guard editor.mayClose() else { return }  // unsaved: the first close only warns
            if editor.edited {
                shaderShowing(editor.url)?.reloadFile()
                documentShowing(editor.url)?.reloadFile()
            }  // dropped: show the file again
            editor.close()
            editors[id] = nil
        }
        let wasTerminal = terminal(id) != nil
        (panes[id] as? ShaderNode)?.stop()
        (panes[id] as? ClipNode)?.stop()
        (panes[id] as? SyphonOutNode)?.stop()
        (panes[id] as? NDIOutNode)?.stop()
        (panes[id] as? NDIInNode)?.stop()
        (panes[id] as? OutputNode)?.stop()
        if let web = panes[id] as? WebNode {
            web.setSuspended(true)
            web.paneView.removeFromSuperview()
        }
        syphonPublishers.removeValue(forKey: id)?.stop()
        signalEngine.resetState(for: id)
        liveThumbs.removeNode(id)
        context.sharedSatinPreviewRenderer.removeCachedModel(id)
        patchbayState.removeNodeState(id)
        if let name = graph.snapshot.nodes[id]?.name {
            patches.removeNode(name)
            controlSurface.removeNode(name)
            if timeline.removeNode(name) {
                let eval = timeline.evaluateCurrentTracks()
                lastTimelineTrackValues = eval.busUpdates
                lastTimelineNamedValues = eval.trackValues
                syncTimelineNodes()
                onDeckChanged?()
            }
        }
        patched[id] = nil
        adjustedPictures[id] = nil
        reportedErrors[id] = nil
        (panes[id] as? CameraInNode)?.stop()
        panes[id] = nil
        if externalClock.source == .ltc { refreshLTCAudioTap() }
        startValues[id] = nil
        labels[id] = nil
        errorLabels[id] = nil
        statusLabels[id] = nil
        if selectedTag == id { selectedTag = nil }
        if lastPreview == id { lastPreview = nil }
        try? graph.remove(id)
        minimized.removeAll { $0 == id }
        if soloed?.id == id { soloed = nil } else { soloed?.others.removeAll { $0 == id } }
        paneLayout = paneLayout?.removing(id)
        if let remaining = paneLayout {
            if focused == id { focused = remaining.panes.first }
            fitToView()
            return
        }
        if !minimized.isEmpty {
            let restored = minimized.removeFirst()
            finishRestoreMinimized(restored)
            paneLayout = .pane(restored)
            focused = restored
            fitToView()
            return
        }
        if config.studioLayout || isReloadingWorkspace {
            focused = nil
            fitToView()
            return
        }
        if !wasTerminal {
            focused = nil
            try? addPane(sideBySide: true)
            return
        }
        NSApp.terminate(nil)
    }

    func focus(offset: Int) {
        guard let order = paneLayout?.panes, let current = focused.flatMap(order.firstIndex(of:)) else { return }
        focused = order[(current + offset + order.count) % order.count]
        needsPresent = true
    }

    @objc func splitRight(_ sender: Any?) { try? addPane(sideBySide: true) }

    @objc func splitDown(_ sender: Any?) { try? addPane(sideBySide: false) }
    @objc func closeFocusedPane(_ sender: Any?) { focused.map(closePane) }
    @objc func focusNextPane(_ sender: Any?) { focus(offset: 1) }
    @objc func focusPreviousPane(_ sender: Any?) { focus(offset: -1) }

}
