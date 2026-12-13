import AppKit
import KramaCommands
import KramaCore
import KramaRender
import Metal
import QuartzCore
import simd
import SwiftUI
import UniformTypeIdentifiers

/// Double-buffered GPU thumbnail pool (`180×102` `.bgra8Unorm`) so Patchbay & Glass live previews
/// never run full-res 1080p CPU readbacks (`8.3 MB` + `NSImage.lockFocus` scale) on the main thread.
@MainActor
final class LiveThumbPool {
    private struct Slot {
        var textures: [MTLTexture]
        var nextWrite: Int = 0
        var readyIndex: Int?
        var readyRevision: Int = 0
        var nextRevision: Int = 1
        var lastEncode: CFTimeInterval = 0
        var cachedImage: (revision: Int, image: CGImage)?
    }

    private var slots: [NodeID: Slot] = [:]
    private var lastBatchEncode: CFTimeInterval = 0
    private let thumbWidth = 180
    private let thumbHeight = 102
    private var scratchBytes: [UInt8] = []
    /// Optional active inline-editor node rendered at 480×270 for sharp live preview.
    var priorityID: NodeID?

    func removeNode(_ id: NodeID) {
        slots[id] = nil
    }

    func encode(nodes: [NodeID], panes: [NodeID: CanvasNode], renderedIDs: Set<NodeID> = [], context: RenderContext,
                compositor: Compositor, clear: MTLClearColor, on commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        // Encode thumbnails up to ~20 Hz max; GPU writes one ping/pong slot while CPU reads the completed other slot.
        guard (now - lastBatchEncode) >= 0.048 else { return }
        lastBatchEncode = now

        var encoded: [(NodeID, Int, Int)] = []
        for id in nodes {
            guard let tex = panes[id]?.outputTexture, tex.width > 0, tex.height > 0 else { continue }
            let targetW = (id == priorityID) ? 480 : thumbWidth
            let targetH = (id == priorityID) ? 270 : thumbHeight
            var slot: Slot
            if let existing = slots[id], existing.textures.first?.width == targetW, existing.textures.first?.height == targetH {
                slot = existing
            } else {
                guard let t0 = try? context.makeTarget(width: targetW, height: targetH),
                      let t1 = try? context.makeTarget(width: targetW, height: targetH) else { continue }
                slot = Slot(textures: [t0, t1])
            }
            guard slot.textures.count == 2 else { continue }
            // Skip re-encoding idle nodes if they already have a completed frame unless they rendered or never encoded.
            if slot.readyIndex != nil && !renderedIDs.contains(id) && !(panes[id]?.needsRender ?? false) && (now - slot.lastEncode) < 0.25 {
                slots[id] = slot
                continue
            }
            let writeIdx = slot.nextWrite % 2
            let rev = slot.nextRevision
            slot.nextWrite += 1
            slot.nextRevision += 1
            slot.lastEncode = now
            slots[id] = slot

            let dst = slot.textures[writeIdx]
            var placement = Placement(texture: tex, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            let alphaMode = panes[id]?.outputAlphaMode ?? .opaque
            placement.transparent = alphaMode != .opaque
            placement.straightAlpha = alphaMode == .straight
            compositor.draw([placement], into: dst, clear: clear, commandBuffer: commandBuffer)
            encoded.append((id, writeIdx, rev))
        }
        guard !encoded.isEmpty else { return }
        let batch = encoded
        commandBuffer.addCompletedHandler { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (id, idx, rev) in batch {
                    if var s = self.slots[id], rev > s.readyRevision {
                        s.readyIndex = idx
                        s.readyRevision = rev
                        self.slots[id] = s
                    }
                }
            }
        }
    }

    func thumbnail(for id: NodeID) -> (revision: Int, image: CGImage)? {
        guard var slot = slots[id], let ready = slot.readyIndex else { return nil }
        if let cached = slot.cachedImage, cached.revision == slot.readyRevision {
            return (slot.readyRevision, cached.image)
        }
        let tex = slot.textures[ready]
        let w = tex.width, h = tex.height
        guard w > 0, h > 0 else { return nil }
        let byteCount = w * h * 4
        if scratchBytes.count != byteCount {
            scratchBytes = [UInt8](repeating: 0, count: byteCount)
        }
        let copiedData: Data = scratchBytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return Data() }
            tex.getBytes(base, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return Data(bytes: base, count: byteCount)
        }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let provider = CGDataProvider(data: copiedData as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: info),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            return nil
        }
        slot.cachedImage = (slot.readyRevision, cg)
        slots[id] = slot
        return (slot.readyRevision, cg)
    }
}

extension CanvasView {
    func encodeLiveThumbnails(on commandBuffer: MTLCommandBuffer) {
        var needed: [NodeID] = []
        if patchbayState.activeLens == .patchbay {
            needed = allPanes
        } else if !patchbayState.pinnedToGlass.isEmpty {
            needed = allPanes.filter { patchbayState.pinnedToGlass.contains($0) }
        }
        guard !needed.isEmpty else { return }
        liveThumbs.encode(nodes: needed, panes: panes, renderedIDs: lastRenderedNodeIDs, context: context, compositor: compositor, clear: clear, on: commandBuffer)
    }
    // MARK: Phase 7 Signal & Vision Bus Evaluation

    func evaluateSignalNodes() {
        let time = masterClock.seconds
        let dt = masterClock.deltaSeconds

        let vals = signalEngine.evaluate(graph: graph.snapshot, time: time, dt: dt, bpm: bpm, frameIndex: masterClock.frameIndex, bypassed: patchbayState.bypassed, paramOverrides: patched)
        for (id, value) in vals {
            if let name = graph.snapshot.nodes[id]?.name {
                signalHistory.record(value, for: "sig:\(name)")
            }
            if let tile = panes[id] as? SignalTileNode {
                tile.currentValue = value
                if let spread = signalEngine.spreads[id] {
                    tile.spreadValues = spread.values
                }
                if let preview = signalEngine.dataPreviews[id] {
                    tile.subtitle = preview
                }
            }
        }
        let resolveSignalInput: (NodeID, String) -> Double? = { targetID, port in
            self.graph.snapshot.wires.first(where: { $0.to == targetID && $0.toPort == port }).flatMap { w in
                if let bands = self.panes[w.from] as? AudioBandsNode {
                    return bands.signalValues()[w.fromPort] ?? bands.primarySignalValue
                }
                if let sig = self.signalEngine.outputs[w.from] { return sig }
                if let n = self.panes[w.from] as? NoiseNode { return n.signalValue }
                if let r = self.panes[w.from] as? RampNode { return r.signalValue }
                if let web = self.panes[w.from] as? WebNode { return web.emittedSignals.values.first ?? 0 }
                if let v = self.panes[w.from] as? VisionTrackerNode { return v.signalValues()[w.fromPort] ?? v.magnitude }
                if let p = self.panes[w.from] as? VisionPoseNode { return p.signalValues()[w.fromPort] ?? p.primarySignalValue }
                if let m = self.panes[w.from] as? MLXNode { return m.primarySignalValue }
                if let a = self.panes[w.from] as? AgentNode { return a.primarySignalValue }
                return nil
            }
        }
        let firstAudioNode = allPanes.lazy.compactMap { self.panes[$0] as? AudioNode }.first
        // Record driven setting sparklines & signal/vision/audio-bands/noise/ramp node telemetry in topological order.
        for id in graph.snapshot.evaluationOrder(for: allPanes) {
            guard let pane = panes[id] else { continue }
            if let bands = pane as? AudioBandsNode {
                bands.stepAnalysis(audioNode: firstAudioNode, time: time, dt: dt, bpm: bpm)
                signalEngine.setExternalPortOutputs(bands.signalValues(), primary: bands.primarySignalValue, for: id)
                if let name = graph.snapshot.nodes[id]?.name {
                    signalHistory.record(bands.primarySignalValue, for: "sig:\(name)")
                }
            }
            if let vision = pane as? VisionTrackerNode, let name = graph.snapshot.nodes[id]?.name {
                let vals = vision.signalValues()
                signalEngine.setExternalPortOutputs(vals, primary: vision.magnitude, for: id)
                for (k, v) in vals {
                    signalHistory.record(v, for: "vision:\(name):\(k)")
                }
                signalHistory.record(vision.magnitude, for: "sig:\(name)")
            }
            if let pose = pane as? VisionPoseNode, let name = graph.snapshot.nodes[id]?.name {
                let vals = pose.signalValues()
                signalEngine.setExternalPortOutputs(vals, primary: pose.primarySignalValue, for: id)
                for (k, v) in vals {
                    signalHistory.record(v, for: "vision:\(name):\(k)")
                }
                signalHistory.record(pose.primarySignalValue, for: "sig:\(name)")
            }
            if let mlx = pane as? MLXNode {
                signalEngine.setExternalOutput(mlx.primarySignalValue, for: id)
                signalEngine.setExternalDataPreview(mlx.dataOutputText, for: id)
                if let name = graph.snapshot.nodes[id]?.name {
                    signalHistory.record(mlx.primarySignalValue, for: "sig:\(name)")
                }
            }
            if let agent = pane as? AgentNode {
                let trigVal = resolveSignalInput(id, "trigger")
                let wiredData: String? = graph.snapshot.wires
                    .first(where: { $0.to == id && $0.toPort == "data" })
                    .flatMap { signalEngine.dataPreviews[$0.from] }
                agent.evaluateTrigger(signalValue: trigVal, wiredData: wiredData)
                signalEngine.setExternalOutput(agent.primarySignalValue, for: id)
                if !agent.dataOutputText.isEmpty {
                    signalEngine.setExternalDataPreview(agent.dataOutputText, for: id)
                }
                if let name = graph.snapshot.nodes[id]?.name {
                    signalHistory.record(agent.primarySignalValue, for: "sig:\(name)")
                }
            }
            if let noise = pane as? NoiseNode {
                noise.setWiredPhase(resolveSignalInput(id, "phase"))
                signalEngine.setExternalOutput(noise.signalValue, for: id)
                if let name = graph.snapshot.nodes[id]?.name {
                    signalHistory.record(noise.signalValue, for: "sig:\(name)")
                }
            }
            if let ramp = pane as? RampNode {
                ramp.setWiredPhase(resolveSignalInput(id, "phase"))
                signalEngine.setExternalOutput(ramp.signalValue, for: id)
                if let name = graph.snapshot.nodes[id]?.name {
                    signalHistory.record(ramp.signalValue, for: "sig:\(name)")
                }
            }
            if pane is MonitorNode {
                if let inWire = graph.snapshot.wires.first(where: { $0.to == id && $0.toPort == "in" }) {
                    let srcID = inWire.from
                    let srcPort = inWire.fromPort
                    if signalEngine.outputs[srcID] != nil
                        || signalEngine.portOutputs[srcID] != nil
                        || signalEngine.spreads[srcID] != nil
                        || signalEngine.dataPreviews[srcID] != nil {
                        signalEngine.copyOutputs(from: srcID, port: srcPort, to: id)
                    } else if let audio = panes[srcID] as? AudioNode {
                        let vals = audio.signals.mapValues { Double($0) }
                        let primary = vals[srcPort] ?? vals["rms"] ?? 0
                        signalEngine.setExternalPortOutputs(vals, primary: primary, for: id)
                    } else if let web = panes[srcID] as? WebNode, !web.emittedSignals.isEmpty {
                        let primary = web.emittedSignals[srcPort] ?? web.emittedSignals.values.first ?? 0
                        signalEngine.setExternalPortOutputs(web.emittedSignals, primary: primary, for: id)
                    } else {
                        signalEngine.clearOutputs(for: id)
                    }
                    if let outVal = signalEngine.outputs[id], let name = graph.snapshot.nodes[id]?.name {
                        signalHistory.record(outVal, for: "sig:\(name)")
                    }
                } else {
                    signalEngine.clearOutputs(for: id)
                }
            }
        }
        // Forward subscribed live streams (clock, audio bands, signals) into active WebNodes.
        let hasSubscribers = panes.values.contains { ($0 as? WebNode)?.subscribedPatterns.isEmpty == false }
        if hasSubscribers {
            let beatPhase = masterClock.beatPhase
            deliverBusToWebNodes(address: "/time/beat", value: .number(beatPhase))
            for (id, node) in panes {
                if let audio = node as? AudioNode, let name = graph.snapshot.nodes[id]?.name {
                    for (band, val) in audio.signals {
                        deliverBusToWebNodes(address: "/audio/\(name)/\(band)", value: .number(Double(val)))
                    }
                }
            }
            for (id, val) in signalEngine.outputs {
                if let name = graph.snapshot.nodes[id]?.name {
                    deliverBusToWebNodes(address: "/sig/\(name)", value: .number(val))
                }
            }
        }
        for patch in patches.patches {
            if let (nodeName, setting) = Bus.nodeParts(patch.target),
               let id = graph.snapshot.node(named: nodeName)?.id,
               let norm = normalizedSetting(id, setting) {
                signalHistory.record(norm, for: "param:\(nodeName)/\(setting)")
            }
        }
    }

    /// Resolves Phase 7 `/sig/<node>/out`, `/vision/track/<node>/<field>`, and shorthand
    /// `sig.<node>` / `vision.<node>.<field>` addresses.
    func signalBusValue(_ address: String) -> Double? {
        let parts = address.split(separator: "/").map(String.init)
        if parts.count >= 2 && parts[0] == "sig" {
            let name = parts[1]
            let port = parts.count >= 3 ? parts[2] : "out"
            if let id = graph.snapshot.node(named: name)?.id {
                if let bands = panes[id] as? AudioBandsNode {
                    return bands.signalValues()[port] ?? bands.primarySignalValue
                }
                return signalEngine.outputValue(for: id, port: port)
            }
        }
        if parts.count >= 4 && parts[0] == "vision" && (parts[1] == "track" || parts[1] == "pose") {
            let name = parts[2]
            let field = parts[3]
            if let id = graph.snapshot.node(named: name)?.id {
                if let vision = panes[id] as? VisionTrackerNode { return vision.signalValues()[field] }
                if let pose = panes[id] as? VisionPoseNode { return pose.signalValues()[field] }
            }
        }
        if parts.count >= 3 && parts[0] == "vision" {
            let name = parts[1]
            let field = parts[2]
            if let id = graph.snapshot.node(named: name)?.id {
                if let pose = panes[id] as? VisionPoseNode { return pose.signalValues()[field] }
                if let vision = panes[id] as? VisionTrackerNode { return vision.signalValues()[field] }
            }
        }
        return nil
    }

    func resolveBusAddressWithSignals(_ expr: String) throws -> String {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("sig.") {
            let rest = trimmed.dropFirst("sig.".count).split(separator: ".").map(String.init)
            guard let name = rest.first, !name.isEmpty else { throw CommandError("use sig.<node>.out") }
            let port = rest.count >= 2 ? rest[1] : "out"
            return "/sig/\(name)/\(port)"
        }
        if trimmed.hasPrefix("vision.") {
            let parts = trimmed.dropFirst("vision.".count).split(separator: ".").map(String.init)
            guard parts.count == 2 else { throw CommandError("use vision.<node>.x|y|vx|vy|mag") }
            return "/vision/track/\(parts[0])/\(parts[1])"
        }
        let names = allPanes.compactMap { graph.snapshot.nodes[$0]?.name }
        let firstAudio = allPanes.first { panes[$0] is AudioNode }.flatMap { graph.snapshot.nodes[$0]?.name }
        return try Bus.address(trimmed, nodes: names, audio: firstAudio, midi: defaultMIDIDevice, gamepad: defaultGamepadDevice)
    }

    func inspectorSparklines(for nodeName: String) -> [String: [Double]] {
        var out: [String: [Double]] = [:]
        guard let id = graph.snapshot.node(named: nodeName)?.id else { return out }
        for spec in paramSpecs(id) {
            let names = spec.kind == .color
                ? [spec.name, "\(spec.name).r", "\(spec.name).g", "\(spec.name).b", "\(spec.name).a"]
                : [spec.name]
            for key in names {
                let trace = signalHistory.trace(for: "param:\(nodeName)/\(key)")
                if trace.count >= 2 { out[key] = trace }
            }
        }
        return out
    }

    // MARK: Node Bypass, Freeze, Pin-to-Glass & Creation

    func setBypass(_ id: NodeID, _ on: Bool) throws {
        guard let name = graph.snapshot.nodes[id]?.name else { throw CommandError("unknown node") }
        if on { patchbayState.bypassed.insert(id) } else { patchbayState.bypassed.remove(id) }
        patchbayState.logCommand("krm bypass \(name) \(on ? "on" : "off")")
        needsPresent = true
        onPatchbayChanged?()
    }

    func setFreeze(_ id: NodeID, _ on: Bool) throws {
        guard let name = graph.snapshot.nodes[id]?.name else { throw CommandError("unknown node") }
        if on { patchbayState.frozen.insert(id) } else { patchbayState.frozen.remove(id) }
        patchbayState.logCommand("krm freeze \(name) \(on ? "on" : "off")")
        needsPresent = true
        onPatchbayChanged?()
    }

    func setPinToGlass(_ id: NodeID, _ on: Bool) throws {
        guard let name = graph.snapshot.nodes[id]?.name else { throw CommandError("unknown node") }
        if on { patchbayState.pinnedToGlass.insert(id) } else { patchbayState.pinnedToGlass.remove(id) }
        patchbayState.logCommand("krm pin \(name) \(on ? "on" : "off")")
        needsPresent = true
        onPatchbayChanged?()
    }

    func deleteFromPatchbay(_ id: NodeID) {
        guard let name = graph.snapshot.nodes[id]?.name else { return }
        if showModeState.isActive {
            showModeNotice = "Show Mode locked — ⇧⌘↩ to unlock"
            return
        }
        patchbayState.logCommand("krm rm \(name)")
        try? remove(named: name)
        onPatchbayChanged?()
    }

    private func addAndPlaceNode(_ record: NodeRecord, build: (NodeID) throws -> CanvasNode) throws -> NodeID {
        let id = try graph.add(record)
        do {
            let node = try build(id)
            try placeVisualNode(node, record: record, id: id)
            return id
        } catch {
            try? graph.remove(id)
            throw error
        }
    }

    @discardableResult
    func addPhase7Node(kind: String, name requestedName: String? = nil) throws -> String {
        if showModeState.isActive { throw CommandError("cannot add nodes while Show Mode is active") }
        let normalizedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = (requestedName?.isEmpty == false ? requestedName! : normalizedKind)
        let unique = graph.snapshot.uniqueName(base)

        if normalizedKind == "mix" { return try openMix(targetName: unique) }
        if normalizedKind == "surface" { return try openSurface(targetName: unique) }
        if normalizedKind == "cue" { return try openCueNode(targetName: unique) }
        if normalizedKind == "timeline" { return try openTimelineNode(targetName: unique) }
        if normalizedKind == "output" { return try openOutput() }
        if normalizedKind == "web" { return try openWeb(target: "krama://welcome", name: requestedName) }
        if normalizedKind == "syphon-in" { return try openSyphonIn(server: requestedName ?? "") }
        if normalizedKind == "camera-in" || normalizedKind == "webcam" { return try openCameraIn(device: "Auto", name: requestedName) }
        if normalizedKind == "monitor" || normalizedKind == "probe" { return try openMonitor(targetName: requestedName) }
        if normalizedKind == "mlx" || normalizedKind == "local-ai" { return try openMLX(targetName: requestedName) }
        if normalizedKind == "vision-pose" || normalizedKind == "pose" || normalizedKind == "hand" || normalizedKind == "face" {
            return try openVisionPose(targetName: requestedName)
        }
        if normalizedKind == "agent" { return try openAgentNode(targetName: requestedName) }
        if normalizedKind == "syphon-out" { return try openSyphonOut(serverName: requestedName ?? "") }
        if normalizedKind == "ndi-in" { return try openNDIIn(source: requestedName ?? "") }
        if normalizedKind == "ndi-out" { return try openNDIOut(streamName: requestedName ?? "") }
        if normalizedKind == "shader-fs" || normalizedKind == "shader-glsl" || normalizedKind == "shader-metal" {
            let ext = String(normalizedKind.dropFirst("shader-".count))
            return try createStarterShaderNode(ext: ext, name: requestedName)
        }

        if normalizedKind == "pass3d" || normalizedKind == "pass" || normalizedKind == "aov" {
            let record = NodeRecord(
                name: unique,
                kind: "pass3d",
                inputs: PassNode.geometryInputPortNames.map { Port($0, .geometry) },
                outputs: [Port("out", .texture)],
                params: PassNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { PassNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add pass3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "splat" || normalizedKind == "3dgs" {
            let record = NodeRecord(
                name: unique,
                kind: "splat",
                inputs: [],
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: SplatNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { try SplatNode(id: $0, url: nil, context: context) }
            patchbayState.logCommand("krm node add splat \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "draft" || normalizedKind == "sheet" {
            let record = NodeRecord(
                name: unique,
                kind: "draft",
                inputs: DraftNode.geometryInputPortNames.map { Port($0, .geometry) },
                outputs: [Port("out", .texture)],
                params: DraftNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { DraftNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add draft \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "stage" || normalizedKind == "venue" {
            let record = NodeRecord(
                name: unique,
                kind: "stage",
                inputs: StageNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + StageNode.textureInputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: StageNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { StageNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add stage \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "mask" {
            let record = NodeRecord(
                name: unique,
                kind: "mask",
                inputs: MaskNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: MaskNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { MaskNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add mask \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "blend" {
            let record = NodeRecord(
                name: unique,
                kind: "blend",
                inputs: BlendNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: BlendNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { BlendNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add blend \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "feedback" || normalizedKind == "trails" {
            let record = NodeRecord(
                name: unique,
                kind: "feedback",
                inputs: FeedbackNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: FeedbackNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { FeedbackNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add feedback \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "transform" || normalizedKind == "xform" || normalizedKind == "transform2d" {
            let record = NodeRecord(
                name: unique,
                kind: "transform",
                inputs: Transform2DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: Transform2DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Transform2DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add transform \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "level" || normalizedKind == "levels" || normalizedKind == "grade" {
            let record = NodeRecord(
                name: unique,
                kind: "level",
                inputs: LevelNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: LevelNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { LevelNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add level \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "blur" || normalizedKind == "gaussian" {
            let record = NodeRecord(
                name: unique,
                kind: "blur",
                inputs: BlurNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: BlurNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { BlurNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add blur \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "switch" || normalizedKind == "select" || normalizedKind == "router" {
            let record = NodeRecord(
                name: unique,
                kind: "switch",
                inputs: SwitchNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: SwitchNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { SwitchNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add switch \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "displace" || normalizedKind == "displacement" || normalizedKind == "warp" {
            let record = NodeRecord(
                name: unique,
                kind: "displace",
                inputs: DisplaceNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: DisplaceNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { DisplaceNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add displace \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "edge" || normalizedKind == "sobel" || normalizedKind == "edges" {
            let record = NodeRecord(
                name: unique,
                kind: "edge",
                inputs: EdgeNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: EdgeNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { EdgeNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add edge \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "key" || normalizedKind == "chromakey" || normalizedKind == "lumakey" || normalizedKind == "keyer" {
            let record = NodeRecord(
                name: unique,
                kind: "key",
                inputs: KeyNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: KeyNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { KeyNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add key \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "lut" || normalizedKind == "cube" || normalizedKind == "lut3d" {
            let record = NodeRecord(
                name: unique,
                kind: "lut",
                inputs: LUTNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: LUTNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { LUTNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add lut \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "audio-bands" || normalizedKind == "audiobands" || normalizedKind == "bands" || normalizedKind == "beat" || normalizedKind == "onset" {
            let record = NodeRecord(
                name: unique,
                kind: "audio-bands",
                inputs: [],
                outputs: AudioBandsNode.signalOutputPortNames.map { Port($0, .signal) } + [Port("out", .texture)],
                params: AudioBandsNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { AudioBandsNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add audio-bands \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "color" {
            let record = NodeRecord(
                name: unique,
                kind: "color",
                inputs: [],
                outputs: [Port("out", .texture)],
                params: ColorNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { ColorNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add color \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "clone" || normalizedKind == "instance" {
            let record = NodeRecord(
                name: unique,
                kind: "clone",
                inputs: CloneNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + [Port("material", .data)]
                    + CloneNode.textureInputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: CloneNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { id in
                let node = try CloneNode(id: id, context: context)
                node.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                return node
            }
            patchbayState.logCommand("krm node add clone \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "array3d" || normalizedKind == "array" {
            let record = NodeRecord(
                name: unique,
                kind: "array3d",
                inputs: Array3DNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + [Port("material", .data)]
                    + Model3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Array3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { id in
                let node = try Array3DNode(id: id, context: context)
                node.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                return node
            }
            patchbayState.logCommand("krm node add array3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "particles3d" || normalizedKind == "particles" || normalizedKind == "particle" {
            let record = NodeRecord(
                name: unique,
                kind: "particles3d",
                inputs: Particles3DNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + [Port("material", .data)]
                    + Particles3DNode.textureInputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Particles3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { id in
                let node = try Particles3DNode(id: id, context: context)
                node.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                return node
            }
            patchbayState.logCommand("krm node add particles3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "shape3d" || normalizedKind == "shape3" || normalizedKind == "geo" {
            let record = NodeRecord(
                name: unique,
                kind: "shape3d",
                inputs: [Port("material", .data)] + Model3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Shape3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { id in
                let node = try Shape3DNode(id: id, context: context)
                node.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                return node
            }
            patchbayState.logCommand("krm node add shape3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "text3d" || normalizedKind == "text3" || normalizedKind == "extrude" {
            let record = NodeRecord(
                name: unique,
                kind: "text3d",
                inputs: [Port("material", .data)] + Model3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Text3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { id in
                let node = try Text3DNode(id: id, context: context)
                node.applyStageSettings(
                    renderPass: config.stageRenderPass,
                    showGrid: config.stageShowGrid,
                    showAxes: config.stageShowAxes,
                    background: config.stageBackground
                )
                return node
            }
            patchbayState.logCommand("krm node add text3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "cam3d" || normalizedKind == "camera3d" || normalizedKind == "camera" || normalizedKind == "cam" {
            let record = NodeRecord(
                name: unique,
                kind: "cam3d",
                inputs: Camera3DNode.inputPortNames.map { Port($0, .geometry) },
                outputs: [Port("cam", .data), Port("out", .texture)],
                params: Camera3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Camera3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add cam3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "light3d" || normalizedKind == "light" {
            let record = NodeRecord(
                name: unique,
                kind: "light3d",
                inputs: Light3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: Light3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Light3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add light3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "env3d" || normalizedKind == "env" || normalizedKind == "hdri" {
            let record = NodeRecord(
                name: unique,
                kind: "env3d",
                inputs: Environment3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: Environment3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Environment3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add env3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "mat3d" || normalizedKind == "material" || normalizedKind == "pbr" {
            let record = NodeRecord(
                name: unique,
                kind: "mat3d",
                inputs: Material3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("mat", .data), Port("out", .texture)],
                params: Material3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Material3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add mat3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "pointmat" || normalizedKind == "point_material" || normalizedKind == "pointmaterial" || normalizedKind == "points_mat" {
            let record = NodeRecord(
                name: unique,
                kind: "pointmat",
                inputs: PointMaterialNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("mat", .data), Port("out", .texture)],
                params: PointMaterialNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { PointMaterialNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add pointmat \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "displace3d" || normalizedKind == "terrain" || normalizedKind == "heightmap" {
            let record = NodeRecord(
                name: unique,
                kind: "displace3d",
                inputs: Displace3DNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + [Port("material", .data)]
                    + Displace3DNode.textureInputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Displace3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { try Displace3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add displace3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "trail3d" || normalizedKind == "trail" || normalizedKind == "ribbon" {
            let record = NodeRecord(
                name: unique,
                kind: "trail3d",
                inputs: Trail3DNode.geometryInputPortNames.map { Port($0, .geometry) }
                    + [Port("material", .data)]
                    + Model3DNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Trail3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { try Trail3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add trail3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "raymarch" || normalizedKind == "sdf" || normalizedKind == "metaballs" {
            let record = NodeRecord(
                name: unique,
                kind: "raymarch",
                inputs: RaymarchNode.geometryInputPortNames.map { Port($0, .geometry) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: RaymarchNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { RaymarchNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add raymarch \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "outline" || normalizedKind == "toon" || normalizedKind == "jfa" || normalizedKind == "silhouette" {
            let record = NodeRecord(
                name: unique,
                kind: "outline",
                inputs: OutlineNode.inputPortNames.map { Port($0, .texture) },
                outputs: [Port("out", .texture)],
                params: OutlineNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { OutlineNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add outline \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "merge3d" || normalizedKind == "merge" || normalizedKind == "join3d" || normalizedKind == "group3d" {
            let record = NodeRecord(
                name: unique,
                kind: "merge3d",
                inputs: Merge3DNode.geometryInputPortNames.map { Port($0, .geometry, multiple: true) },
                outputs: [Port("geo", .geometry), Port("out", .texture)],
                params: Merge3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Merge3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add merge3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "render3d" || normalizedKind == "render" || normalizedKind == "satin" {
            let record = NodeRecord(
                name: unique,
                kind: "render3d",
                inputs: Render3DNode.geometryInputPortNames.map { Port($0, .geometry, multiple: true) }
                    + Render3DNode.dataInputPortNames.map { Port($0, .data) }
                    + Render3DNode.textureInputPortNames.map { Port($0, .texture) },
                outputs: Render3DNode.outputPortNames.map { Port($0, .texture) },
                params: Render3DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Render3DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add render3d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "shape2d" || normalizedKind == "shape" {
            let record = NodeRecord(
                name: unique,
                kind: "shape2d",
                inputs: [],
                outputs: [Port("out", .texture)],
                params: Shape2DNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { Shape2DNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add shape2d \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "noise" {
            let record = NodeRecord(
                name: unique,
                kind: "noise",
                inputs: [Port("phase", .signal)],
                outputs: [Port("out", .texture), Port("signal", .signal)],
                params: NoiseNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { NoiseNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add noise \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "ramp" {
            let record = NodeRecord(
                name: unique,
                kind: "ramp",
                inputs: [Port("in", .texture), Port("phase", .signal)],
                outputs: [Port("out", .texture), Port("signal", .signal)],
                params: RampNode.defaultParams
            )
            _ = try addAndPlaceNode(record) { RampNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add ramp \(unique)")
            onPatchbayChanged?()
            return unique
        }
        if normalizedKind == "vision" {
            let ports = SignalNodeEngine.defaultPorts(for: "vision")
            let record = NodeRecord(name: unique, kind: "vision", inputs: ports.inputs, outputs: ports.outputs)
            _ = try addAndPlaceNode(record) { VisionTrackerNode(id: $0, context: context) }
            patchbayState.logCommand("krm node add vision \(unique)")
            onPatchbayChanged?()
            return unique
        }

        let canonicalSignalKind: String = {
            if normalizedKind == "remap" || normalizedKind == "number-remap" { return "map" }
            if normalizedKind == "count" { return "counter" }
            if normalizedKind == "cmp" { return "compare" }
            if normalizedKind == "demux" { return "gate" }
            if normalizedKind == "samplehold" || normalizedKind == "sh" || normalizedKind == "s&h" { return "sample-hold" }
            if normalizedKind == "lag" { return "delay" }
            if normalizedKind == "oscout" { return "osc-out" }
            if normalizedKind == "midiout" { return "midi-out" }
            if normalizedKind == "dmx-out" || normalizedKind == "artnet" || normalizedKind == "art-net" { return "dmx" }
            return normalizedKind
        }()

        guard SignalNodeEngine.signalNodeKinds.contains(canonicalSignalKind) else {
            throw CommandError("unknown node kind '\(kind)'. Try: noise, lfo, envelope, sequencer, math, map, counter, compare, gate, sample-hold, delay, smooth, trigger, clock, osc-out, midi-out, dmx, spread, data-table, http, pd, vision, mix, surface, cue, output, syphon-in, syphon-out, ndi-in, ndi-out, shader-fs, shader-glsl, shader-metal")
        }

        let ports = SignalNodeEngine.defaultPorts(for: canonicalSignalKind)
        let defaults = SignalNodeEngine.defaultParams(for: canonicalSignalKind)
        let record = NodeRecord(name: unique, kind: canonicalSignalKind, inputs: ports.inputs, outputs: ports.outputs, params: defaults)
        let id = try graph.add(record)
        let tile = SignalTileNode(id: id, kind: canonicalSignalKind, context: context)
        if canonicalSignalKind == "pd" {
            signalEngine.setPdSource("#N canvas 0 50 450 300 12;\n#X obj 40 40 osc~ 0.5;\n#X obj 40 100 outlet~;\n#X connect 0 0 1 0;\n", for: id)
        }
        try placeVisualNode(tile, record: record, id: id, autoPublish: false)
        patchbayState.logCommand("krm node add \(canonicalSignalKind) \(unique)")
        onPatchbayChanged?()
        return unique
    }

    /// Creates a live starter shader (`.fs`, `.glsl`, or `.metal`) in a scratch folder and opens it as a node.
    @discardableResult
    func createStarterShaderNode(ext: String, name requestedName: String? = nil) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-shaders", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rawBase = (requestedName?.isEmpty == false ? requestedName! : "shader")
        let safeBase = rawBase.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        let base = safeBase.isEmpty ? "shader" : safeBase
        var idx = 1
        var url = dir.appendingPathComponent("\(base).\(ext)")
        while FileManager.default.fileExists(atPath: url.path) {
            idx += 1
            url = dir.appendingPathComponent("\(base)_\(idx).\(ext)")
        }
        _ = try newShader(path: url.path)
        let nodeName = try preview(path: url.path)
        patchbayState.logCommand("krm new \(url.path)")
        onPatchbayChanged?()
        return nodeName
    }

    /// Handles Patchbay `Nodes` / `Add Node` menu clicks, opening file or window pickers for interactive kinds.
    func addPatchbayMenuNode(_ kind: String) {
        guard !showModeState.isActive else { return }
        switch kind {
        case "app":
            _ = try? pickAndCaptureWindow()
        case "audio":
            openFilePickerForNode(title: "Open Audio File",
                                  extensions: ["wav", "aif", "aiff", "mp3", "m4a", "aac", "flac", "caf"])
        case "shader-file":
            openFilePickerForNode(title: "Open Shader File",
                                  extensions: ["fs", "glsl", "metal", "frag", "vert", "vs"])
        case "media":
            openFilePickerForNode(title: "Open Video or Image",
                                  extensions: ["mov", "mp4", "m4v", "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "tif", "bmp"])
        case "document":
            openFilePickerForNode(title: "Open Document",
                                  extensions: ["txt", "text", "log", "md", "markdown", "pdf"])
        case "model":
            openFilePickerForNode(title: "Open 3D Model",
                                  extensions: Array(Model3DNode.supportedExtensions).sorted())
        default:
            _ = try? addPhase7Node(kind: kind)
        }
    }

    private func pickAndCaptureWindow() throws -> String {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let windows = LiveAppNode.listWindows().filter { $0.pid != selfPID }
        guard !windows.isEmpty else {
            throw CommandError("no external application windows found to capture")
        }
        let alert = NSAlert()
        alert.messageText = "Capture Application Window"
        alert.informativeText = "Choose a live macOS window to stream into Patchbay via ScreenCaptureKit."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        for win in windows {
            let label = win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)"
            popup.addItem(withTitle: label)
        }
        alert.accessoryView = popup
        alert.addButton(withTitle: "Capture")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return "" }
        let idx = popup.indexOfSelectedItem
        guard windows.indices.contains(idx) else { return "" }
        let name = try captureWindow(target: "wid:\(windows[idx].windowID)")
        patchbayState.logCommand("krm capture wid:\(windows[idx].windowID)")
        onPatchbayChanged?()
        return name
    }

    private func openFilePickerForNode(title: String, extensions: [String]) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        let handleSelection: ([URL]) -> Void = { [weak self] urls in
            guard let self else { return }
            for url in urls {
                if (try? self.preview(path: url.path)) != nil {
                    self.patchbayState.logCommand("krm open \(url.path)")
                }
            }
            self.onPatchbayChanged?()
        }
        if let win = window {
            panel.beginSheetModal(for: win) { response in
                if response == .OK { handleSelection(panel.urls) }
            }
        } else if panel.runModal() == .OK {
            handleSelection(panel.urls)
        }
    }

    func assignPatchbayPositionOnCreate(for id: NodeID) {
        let target: Point2D
        if let drop = pendingPatchbayDropPoint {
            pendingPatchbayDropPoint = nil
            target = nonOverlappingPatchbayPoint(near: drop, excluding: id)
        } else if patchbayState.activeLens == .patchbay, let center = patchbayViewportAnchor?() {
            target = nonOverlappingPatchbayPoint(near: center, excluding: id)
        } else {
            let idx = max(0, allPanes.count - 1)
            target = PatchbayState.defaultGridPosition(index: idx)
        }
        patchbayState.setPosition(target, for: id, lens: .patchbay)
    }

    private func nonOverlappingPatchbayPoint(near anchor: Point2D, excluding id: NodeID) -> Point2D {
        let activeGroup = patchbayState.activeGroupID.flatMap { gid in patchbayState.groups.first(where: { $0.id == gid }) }
        let visibleIDs: [NodeID]
        if let activeGroup {
            visibleIDs = activeGroup.memberIDs.filter { graph.snapshot.nodes[$0] != nil && $0 != id }
        } else {
            let grouped = Set(patchbayState.groups.flatMap(\.memberIDs))
            visibleIDs = allPanes.filter { $0 != id && !grouped.contains($0) }
        }
        let existing = visibleIDs.enumerated().map { idx, otherID in
            patchbayState.position(for: otherID, lens: .patchbay, fallbackIndex: idx)
        }
        for step in 0..<24 {
            let col = step % 4
            let row = step / 4
            let candidate = Point2D(x: anchor.x + Double(col) * 38, y: anchor.y + Double(row) * 34)
            let overlaps = existing.contains { pt in
                abs(pt.x - candidate.x) < 32 && abs(pt.y - candidate.y) < 28
            }
            if !overlaps { return candidate }
        }
        return Point2D(x: anchor.x + 36, y: anchor.y + 32)
    }

    func openPdPatchFile(path: String) throws -> String {
        if showModeState.isActive { throw CommandError("cannot open files while Show Mode is active") }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isReadableFile(atPath: path) else { throw CommandError("cannot read \(path)") }
        let source = try String(contentsOf: url, encoding: .utf8)
        let unique = graph.snapshot.uniqueName(url.lastPathComponent)
        let ports = SignalNodeEngine.defaultPorts(for: "pd")
        var params = SignalNodeEngine.defaultParams(for: "pd")
        params["file"] = .string(path)
        let record = NodeRecord(name: unique, kind: "pd", inputs: ports.inputs, outputs: ports.outputs, params: params)
        let id = try graph.add(record)
        let tile = SignalTileNode(id: id, kind: "pd", context: context)
        signalEngine.setPdSource(source, for: id)
        try placeVisualNode(tile, record: record, id: id, autoPublish: false)
        patchbayState.logCommand("krm open \(path)")
        onPatchbayChanged?()
        return unique
    }

    func createGroupNode(name requestedName: String? = nil, members: [NodeID], inlineStack: Bool = false) throws -> String {
        guard !members.isEmpty else { throw CommandError("select at least one node to group") }
        let unique = graph.snapshot.uniqueName(requestedName?.isEmpty == false ? requestedName! : "group")
        let record = NodeRecord(name: unique, kind: "group", inputs: [Port("in", .texture)], outputs: [Port("out", .texture)])
        let id = try graph.add(record)
        let node = GroupNode(id: id, name: unique, memberIDs: members, inlineStack: inlineStack, context: context)
        try placeVisualNode(node, record: record, id: id, autoPublish: false)
        let group = GraphGroup(id: id, name: unique, memberIDs: members, inlineStack: inlineStack)
        patchbayState.groups.append(group)
        let names = members.compactMap { graph.snapshot.nodes[$0]?.name }.joined(separator: " ")
        patchbayState.logCommand("krm group \(unique) \(names)")
        onPatchbayChanged?()
        return unique
    }

    func ungroupNode(named name: String) throws -> String {
        let id = try node(named: name)
        guard patchbayState.groups.contains(where: { $0.id == id }) else {
            throw CommandError("\(name) is not a group node")
        }
        patchbayState.groups.removeAll { $0.id == id }
        if patchbayState.activeGroupID == id {
            patchbayState.activeGroupID = nil
        }
        try remove(named: name)
        patchbayState.logCommand("krm ungroup \(name)")
        onPatchbayChanged?()
        return "ungrouped \(name)"
    }

    func groupTailTexture(for group: GroupNode) -> MTLTexture? {
        for memberID in group.memberIDs.reversed() {
            if let tex = panes[memberID]?.outputTexture { return tex }
        }
        return nil
    }

    func parameterSpecsForSignalNode(_ id: NodeID) -> [ParamSpec] {
        if let rec = graph.snapshot.nodes[id] {
            if SignalNodeEngine.signalNodeKinds.contains(rec.kind) {
                return signalEngine.paramSpecs(for: rec.kind, params: rec.params)
            }
        }
        return []
    }

    // MARK: Patchbay Port Connection & Inline Source Editing

    func connectFromPatchbay(from fromID: NodeID, fromPort: String, to toID: NodeID, toPort: String) {
        if showModeState.isActive {
            showModeNotice = "Show Mode locked — ⇧⌘↩ to unlock"
            return
        }
        guard let fromRec = graph.snapshot.nodes[fromID], let toRec = graph.snapshot.nodes[toID] else { return }
        guard let outPort = fromRec.outputs.first(where: { $0.name == fromPort }) else { return }
        if let inPort = toRec.inputs.first(where: { $0.name == toPort }),
           (outPort.type == inPort.type || outPort.anyType || inPort.anyType) {
            if outPort.type == .texture && !outPort.anyType && !inPort.anyType {
                _ = try? connect(fromRec.name, to: toRec.name, input: toPort)
            } else {
                try? graph.connect(fromID, fromPort, to: toID, toPort)
                patchbayState.logCommand("krm connect \(fromPort == "out" ? fromRec.name : "\(fromRec.name):\(fromPort)") \(toRec.name) \(toPort)")
                needsPresent = true
            }
            onPatchbayChanged?()
            return
        }
        // Connect a signal source to an Inspector-exposed parameter port (or rewire an existing MOD target port).
        let targetAddr = Bus.nodeAddress(toRec.name, toPort)
        let isModOrExposed = patches.patches.contains(where: { $0.target == targetAddr })
            || patchbayState.isParamExposed(toPort, on: toID)
        if outPort.type == .signal,
           isModOrExposed,
           let srcAddr = patchSourceAddress(fromID: fromID, fromPort: fromPort, snapshot: graph.snapshot) {
            _ = try? patch("\(srcAddr) -> \(toRec.name).\(toPort)", range: nil, curve: nil, smooth: nil, invert: false)
            onPatchbayChanged?()
        }
    }

    private func busSourceNode(for address: String, snapshot: GraphSnapshot) -> (id: NodeID, port: String)? {
        let parts = address.split(separator: "/").map(String.init)
        if parts.count >= 2 && parts[0] == "sig", let id = snapshot.node(named: parts[1])?.id {
            let reqPort = parts.count >= 3 ? parts[2] : "out"
            let outs = snapshot.nodes[id]?.outputs ?? []
            let port = outs.first(where: { $0.name == reqPort })?.name
                ?? outs.first(where: { $0.type == .signal })?.name
                ?? "out"
            return (id, port)
        }
        if parts.count >= 4 && parts[0] == "vision" && parts[1] == "track",
           let id = snapshot.node(named: parts[2])?.id {
            return (id, parts[3])
        }
        if parts.count >= 3 && parts[0] == "audio",
           let band = parts.last {
            let audioName = parts[1..<(parts.count - 1)].joined(separator: "/")
            if let id = snapshot.node(named: audioName)?.id {
                let outs = snapshot.nodes[id]?.outputs ?? []
                let port = outs.first(where: { $0.name == band })?.name
                    ?? outs.first(where: { $0.type == .signal })?.name
                    ?? outs.first?.name
                if let port { return (id, port) }
            }
        }
        if parts.count >= 3 && parts[0] == "web" {
            let webName = parts[1..<(parts.count - 1)].joined(separator: "/")
            if let id = snapshot.node(named: webName)?.id {
                return (id, "signal")
            }
        }
        if let (nodeName, _) = Bus.nodeParts(address),
           let id = snapshot.node(named: nodeName)?.id,
           let port = snapshot.nodes[id]?.outputs.first?.name {
            return (id, port)
        }
        return nil
    }

    private func patchSourceAddress(fromID: NodeID, fromPort: String, snapshot: GraphSnapshot) -> String? {
        guard let rec = snapshot.nodes[fromID] else { return nil }
        if SignalNodeEngine.signalNodeKinds.contains(rec.kind) {
            return "/sig/\(rec.name)/\(fromPort)"
        }
        if rec.kind == "noise" || rec.kind == "ramp" {
            return "/sig/\(rec.name)/signal"
        }
        if rec.kind == "vision" {
            return "/vision/track/\(rec.name)/\(fromPort)"
        }
        if rec.kind == "audio" {
            let band = ["rms", "sub", "bass", "mid", "high"].contains(fromPort) ? fromPort : "bass"
            return "/audio/\(rec.name)/\(band)"
        }
        if rec.kind == "web" {
            return "/web/\(rec.name)/value"
        }
        return nil
    }

    func disconnectFromPatchbay(_ wire: PatchbayModel.WireLink) {
        if showModeState.isActive {
            showModeNotice = "Show Mode locked — ⇧⌘↩ to unlock"
            return
        }
        guard let toRec = graph.snapshot.nodes[wire.toID] else { return }
        if wire.isBusPatch {
            let target = Bus.nodeAddress(toRec.name, wire.toPort)
            _ = try? unpatch(target)
        } else {
            graph.disconnect(from: wire.fromID, wire.fromPort, to: wire.toID, wire.toPort)
            let fromName = graph.snapshot.nodes[wire.fromID]?.name ?? ""
            patchbayState.logCommand("krm disconnect \(toRec.name) \(wire.toPort)" + (fromName.isEmpty ? "" : " # from \(fromName)"))
            syncWebTextureCapture()
            needsPresent = true
        }
        onPatchbayChanged?()
    }

    func inlineSource(for id: NodeID) -> String? {
        guard let rec = graph.snapshot.nodes[id] else { return nil }
        if rec.kind == "pd" {
            return signalEngine.pdSources[id] ?? "#N canvas 0 50 450 300 12;\n#X obj 40 40 osc~ 0.5;\n#X obj 40 100 outlet~;\n#X connect 0 0 1 0;\n"
        }
        if case .string(let path)? = rec.params["file"] {
            return try? String(contentsOfFile: path, encoding: .utf8)
        }
        return nil
    }

    func liveCompileInlineSource(for id: NodeID, source: String) -> String? {
        guard let rec = graph.snapshot.nodes[id] else { return nil }
        if rec.kind == "pd" {
            let err = Self.validatePdSource(source)
            signalEngine.setPdSource(source, for: id)
            needsPresent = true
            return err
        }
        if let shader = panes[id] as? ShaderNode {
            shader.compileUnsaved(source)
            needsPresent = true
            return shader.errorText
        }
        if let doc = panes[id] as? DocumentNode, doc.kind != .pdf {
            doc.updateText(source)
            needsPresent = true
            return nil
        }
        return nil
    }

    func revertInlineSource(for id: NodeID, savedSource: String?) {
        guard let rec = graph.snapshot.nodes[id] else { return }
        if rec.kind == "pd", let savedSource {
            signalEngine.setPdSource(savedSource, for: id)
            needsPresent = true
        } else if let shader = panes[id] as? ShaderNode {
            shader.reloadFile()
            needsPresent = true
        }
    }

    private static func validatePdSource(_ source: String) -> String? {
        let joined = source
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")
        let lines = joined.components(separatedBy: .newlines)
        for (idx, raw) in lines.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            if !trimmed.hasSuffix(";") && idx + 1 < lines.count {
                // Allow multi-line statements if the next non-empty line finishes with ';'
                let rest = lines[(idx + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? ""
                if rest.hasSuffix(";") { continue }
            }
            if !trimmed.hasSuffix(";") {
                return "line \(idx + 1): Pd statement must end with ';'"
            }
        }
        return nil
    }

    func saveInlineSource(for id: NodeID, source: String) throws {
        guard let rec = graph.snapshot.nodes[id] else { return }
        if rec.kind == "pd" {
            if case .string(let path)? = rec.params["file"] {
                try source.write(toFile: path, atomically: true, encoding: .utf8)
            }
            signalEngine.setPdSource(source, for: id)
            patchbayState.logCommand("krm edit \(rec.name) --source <pd>")
            needsPresent = true
            onPatchbayChanged?()
            return
        }
        guard case .string(let path)? = rec.params["file"] else { return }
        var targetURL = URL(fileURLWithPath: path)
        if !FileManager.default.isWritableFile(atPath: targetURL.path) {
            // Auto-fork read-only / bundled shaders before saving inline edits (Phase 7.4).
            let forked = try forkShader(rec.name, out: nil)
            guard case .object(let dict) = forked,
                  case .string(let newPath)? = dict["file"] else {
                throw CommandError("could not fork read-only shader \(rec.name)")
            }
            targetURL = URL(fileURLWithPath: newPath)
        }
        try source.write(to: targetURL, atomically: true, encoding: .utf8)
        (panes[id] as? ShaderNode)?.reloadFile()
        if let doc = panes[id] as? DocumentNode, doc.kind != .pdf {
            doc.updateText(source)
        }
        patchbayState.logCommand("krm save \(rec.name)")
        needsPresent = true
        onPatchbayChanged?()
    }

    // MARK: Populate PatchbayModel & Canonical Serialization

    func fillPatchbay(_ model: PatchbayModel) {
        liveThumbs.priorityID = model.editingNode?.id
        if let editID = model.editingNode?.id {
            if let shader = panes[editID] as? ShaderNode {
                let rev = shader.goodRevision + shader.errorRevision
                if model.editingError != shader.errorText { model.editingError = shader.errorText }
                if rev != model.editingLastSeenRevision {
                    model.editingLastSeenRevision = rev
                    model.editingIsCompiling = false
                }
            } else if panes[editID] is DocumentNode {
                if model.editingError != nil { model.editingError = nil }
                if model.editingIsCompiling { model.editingIsCompiling = false }
            }
        }
        let snapshot = graph.snapshot
        let activeGroup = patchbayState.activeGroupID.flatMap { gid in patchbayState.groups.first(where: { $0.id == gid }) }
        if model.activeGroupID != activeGroup?.id { model.activeGroupID = activeGroup?.id }
        if model.activeGroupName != activeGroup?.name { model.activeGroupName = activeGroup?.name }
        if model.groups != patchbayState.groups { model.groups = patchbayState.groups }
        if model.commandLog != patchbayState.commandLog { model.commandLog = patchbayState.commandLog }

        let visibleIDs: [NodeID]
        if let activeGroup {
            visibleIDs = activeGroup.memberIDs.filter { snapshot.nodes[$0] != nil }
        } else {
            let groupedMembers = Set(patchbayState.groups.flatMap(\.memberIDs))
            visibleIDs = allPanes.filter { !groupedMembers.contains($0) }
        }

        let visibleSet = Set(visibleIDs)
        let prunedSelection = model.selectedNodeIDs.intersection(visibleSet)
        if prunedSelection != model.selectedNodeIDs {
            model.setSelection(prunedSelection)
        } else if let sel = model.selectedNodeID, !visibleSet.contains(sel) {
            model.selectOnly(nil)
        }
        var wireLinks: [PatchbayModel.WireLink] = []
        func resolvedWireType(from nodeID: NodeID, port: String, depth: Int = 0) -> WireType? {
            guard depth < 8, let rec = snapshot.nodes[nodeID],
                  let outPort = rec.outputs.first(where: { $0.name == port }) else { return nil }
            if !outPort.anyType { return outPort.type }
            if let up = snapshot.wires.first(where: { $0.to == nodeID && $0.toPort == "in" }) {
                return resolvedWireType(from: up.from, port: up.fromPort, depth: depth + 1)
            }
            return nil
        }
        for w in snapshot.wires where visibleSet.contains(w.from) && visibleSet.contains(w.to) {
            let toPortType = snapshot.nodes[w.to]?.inputs.first(where: { $0.name == w.toPort && !$0.anyType })?.type
            let portType = resolvedWireType(from: w.from, port: w.fromPort) ?? toPortType ?? .data
            wireLinks.append(PatchbayModel.WireLink(
                fromID: w.from, fromPort: w.fromPort, toID: w.to, toPort: w.toPort,
                type: portType, isBusPatch: false
            ))
        }

        // Visualize Inspector MOD patches (`patches.patches`) as dashed signal wires and card MOD tags.
        var modPortsByNode: [NodeID: [String]] = [:]
        var externalModsByNode: [NodeID: [String]] = [:]
        var modPatchByWireID: [String: Patch] = [:]
        for patch in patches.patches {
            guard let (toName, setting) = Bus.nodeParts(patch.target),
                  let toID = snapshot.node(named: toName)?.id,
                  visibleSet.contains(toID) else { continue }
            if let from = busSourceNode(for: patch.source, snapshot: snapshot), visibleSet.contains(from.id) {
                var list = modPortsByNode[toID] ?? []
                if !list.contains(setting) { list.append(setting) }
                modPortsByNode[toID] = list
                let link = PatchbayModel.WireLink(
                    fromID: from.id, fromPort: from.port, toID: toID, toPort: setting,
                    type: .signal, isBusPatch: true
                )
                wireLinks.append(link)
                modPatchByWireID[link.id] = patch
            } else {
                var ext = externalModsByNode[toID] ?? []
                if !ext.contains(setting) { ext.append(setting) }
                externalModsByNode[toID] = ext
            }
        }

        let wantScopeTraces = model.drawerOpen && model.drawerTab == .scope
        var cards: [PatchbayModel.NodeCard] = []
        cards.reserveCapacity(visibleIDs.count)
        for (idx, id) in visibleIDs.enumerated() {
            guard let rec = snapshot.nodes[id] else { continue }
            let pos = patchbayState.position(for: id, lens: .patchbay, fallbackIndex: idx)
            let isEditableDoc = (panes[id] as? DocumentNode).map { $0.kind != .pdf } ?? false
            let canEdit = rec.kind == "pd" || rec.kind == "shader" || isEditableDoc || (rec.params["file"] != nil && panes[id] is ShaderNode)
            let exposedNames = patchbayState.exposedParams[id] ?? []
            var extraParamNames: [String] = []
            for name in exposedNames where !rec.inputs.contains(where: { $0.name == name }) && !extraParamNames.contains(name) {
                extraParamNames.append(name)
            }
            for name in (modPortsByNode[id] ?? []) where !rec.inputs.contains(where: { $0.name == name }) && !extraParamNames.contains(name) {
                extraParamNames.append(name)
            }
            let cardInputs = rec.inputs + extraParamNames.map { Port($0, .signal) }
            cards.append(PatchbayModel.NodeCard(
                id: id,
                name: rec.name,
                kind: rec.kind,
                position: pos,
                inputs: cardInputs,
                outputs: rec.outputs,
                bypassed: patchbayState.bypassed.contains(id),
                frozen: patchbayState.frozen.contains(id),
                pinned: patchbayState.pinnedToGlass.contains(id),
                isGroup: panes[id] is GroupNode,
                canEditSource: canEdit,
                modPorts: Set(modPortsByNode[id] ?? []),
                exposedPorts: Set(exposedNames),
                externalMods: externalModsByNode[id] ?? []
            ))

            let live = model.liveState(for: id)
            if let mon = panes[id] as? MonitorNode {
                if live.monitorHeader != mon.cardHeader { live.monitorHeader = mon.cardHeader }
                if live.monitorLines != mon.cardLines { live.monitorLines = mon.cardLines }
            } else if let agent = panes[id] as? AgentNode {
                if live.monitorHeader != agent.cardHeader { live.monitorHeader = agent.cardHeader }
                if live.monitorLines != agent.cardLines { live.monitorLines = agent.cardLines }
            } else if let thumb = liveThumbs.thumbnail(for: id), live.previewRevision != thumb.revision {
                live.previewRevision = thumb.revision
                live.preview = thumb.image
            }
            let scalar = signalEngine.outputs[id]
            if live.scalarValue != scalar { live.scalarValue = scalar }
            let dataSummary: String? = {
                if let sigSummary = signalEngine.dataPreviews[id] { return sigSummary }
                if let web = panes[id] as? WebNode {
                    return web.urlString
                        .replacingOccurrences(of: "https://", with: "")
                        .replacingOccurrences(of: "http://", with: "")
                }
                return nil
            }()
            if live.dataSummary != dataSummary { live.dataSummary = dataSummary }
            if wantScopeTraces {
                let trace = signalHistory.trace(for: "sig:\(rec.name)")
                if live.sparkline != trace { live.sparkline = trace }
            }
        }
        if model.cards != cards { model.cards = cards }
        if model.wires != wireLinks { model.wires = wireLinks }

        if let hoveredID = model.hoveredWireID, let wire = wireLinks.first(where: { $0.id == hoveredID }) {
            let summary: String
            if wire.isBusPatch, let modPatch = modPatchByWireID[wire.id] {
                let val = busValue(modPatch.source) ?? signalEngine.outputs[wire.fromID] ?? 0
                summary = String(format: "MOD · %.3f", val)
            } else {
                switch wire.type {
                case .texture:
                    if let tex = panes[wire.fromID]?.outputTexture { summary = "\(tex.width)×\(tex.height)" } else { summary = "no frame" }
                case .signal:
                    summary = signalEngine.outputs[wire.fromID].map { String(format: "%.3f", $0) } ?? "0.000"
                case .data:
                    summary = signalEngine.dataPreviews[wire.fromID] ?? "data"
                case .geometry:
                    summary = "geom"
                }
            }
            if model.hoveredWireSummary != summary { model.hoveredWireSummary = summary }
        } else if !model.hoveredWireSummary.isEmpty {
            model.hoveredWireSummary = ""
        }

        // Layer 3 — Glass pinned cards across lenses
        var glass: [PatchbayModel.PinnedCard] = []
        for id in allPanes where patchbayState.pinnedToGlass.contains(id) {
            guard let rec = snapshot.nodes[id] else { continue }
            glass.append(PatchbayModel.PinnedCard(
                id: id, name: rec.name, kind: rec.kind,
                bypassed: patchbayState.bypassed.contains(id),
                frozen: patchbayState.frozen.contains(id)
            ))
            let live = model.liveState(for: id)
            if let mon = panes[id] as? MonitorNode {
                if live.monitorHeader != mon.cardHeader { live.monitorHeader = mon.cardHeader }
                if live.monitorLines != mon.cardLines { live.monitorLines = mon.cardLines }
            } else if let agent = panes[id] as? AgentNode {
                if live.monitorHeader != agent.cardHeader { live.monitorHeader = agent.cardHeader }
                if live.monitorLines != agent.cardLines { live.monitorLines = agent.cardLines }
            } else if let thumb = liveThumbs.thumbnail(for: id), live.previewRevision != thumb.revision {
                live.previewRevision = thumb.revision
                live.preview = thumb.image
            }
            let readout = signalEngine.outputs[id].map { String(format: "%.3f", $0) } ?? signalEngine.dataPreviews[id]
            if live.readout != readout { live.readout = readout }
        }
        if model.pinnedCards != glass { model.pinnedCards = glass }

        // Prune live states for removed nodes so unused memory doesn't accumulate.
        let activeIDs = Set(allPanes)
        if model.liveStates.count > activeIDs.count {
            model.liveStates = model.liveStates.filter { activeIDs.contains($0.key) }
        }
    }

    func canonicalStudioTOML() -> String {
        StudioGraphSerializer.serialize(
            graph: graph.snapshot,
            patches: patches.patches,
            macros: macros,
            patchbay: patchbayState
        )
    }

    func exportStudioScript(to path: String? = nil, overwrite: Bool = false) throws -> String {
        let script = StudioScriptExporter.exportScript(
            graph: graph.snapshot,
            patches: patches.patches,
            patchbay: patchbayState
        )
        if let path, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if !overwrite && FileManager.default.fileExists(atPath: expanded) {
                throw CommandError("file already exists: \(expanded); pass --force true to overwrite")
            }
            try script.write(toFile: expanded, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: expanded)
            return expanded
        }
        return script
    }

    func captureWorkspace(name: String = "Workspace") -> StudioWorkspace {
        let snap = graph.snapshot
        let groupMap = Dictionary(uniqueKeysWithValues: patchbayState.groups.map { ($0.id, $0) })

        var nodeEntries: [StudioWorkspace.NodeEntry] = []
        for rec in snap.nodes.values.sorted(by: { $0.name < $1.name }) {
            // Skip GroupNode wrappers because [[groups]] recreates them cleanly from members.
            if rec.kind == "group" { continue }
            var params = rec.params
            for spec in paramSpecs(rec.id) where spec.name != "file" && spec.name != "target" {
                if let live = paramValue(rec.id, spec.name) {
                    params[spec.name] = live
                }
            }
            let pdSrc = rec.kind == "pd" ? (signalEngine.pdSources[rec.id] ?? params["source"].flatMap { if case .string(let s) = $0 { return s }; return nil }) : nil
            let termCwd: String? = (panes[rec.id] as? TerminalNode)?.session.workingDirectory
            let termScrollback: String? = (panes[rec.id] as? TerminalNode)?.session.scrollbackText()

            nodeEntries.append(StudioWorkspace.NodeEntry(
                name: rec.name,
                kind: rec.kind,
                params: params,
                bypassed: patchbayState.bypassed.contains(rec.id),
                frozen: patchbayState.frozen.contains(rec.id),
                pinned: patchbayState.pinnedToGlass.contains(rec.id),
                exposedParams: patchbayState.exposedParams[rec.id] ?? [],
                workbenchPosition: patchbayState.positions[.workbench]?[rec.id],
                patchbayPosition: patchbayState.positions[.patchbay]?[rec.id],
                pdSource: pdSrc,
                terminalCwd: termCwd,
                terminalScrollback: termScrollback
            ))
        }

        let wires = snap.wires.compactMap { w -> StudioWorkspace.WireEntry? in
            guard let fromRec = snap.nodes[w.from], let toRec = snap.nodes[w.to],
                  fromRec.kind != "group", toRec.kind != "group" else { return nil }
            return StudioWorkspace.WireEntry(from: fromRec.name, fromPort: w.fromPort, to: toRec.name, toPort: w.toPort)
        }

        let groups = patchbayState.groups.map { g in
            let members = g.memberIDs.compactMap { snap.nodes[$0]?.name }
            return StudioWorkspace.GroupEntry(name: groupMap[g.id]?.name ?? g.name, members: members, inlineStack: g.inlineStack)
        }.filter { !$0.members.isEmpty }

        let cues = cueStack.cues.map { c in
            StudioWorkspace.CueSnapshot(
                number: c.number, name: c.name, fadeSeconds: c.fadeSeconds,
                targets: c.targets, deckColumn: c.deckColumn, autoFollowSeconds: c.autoFollowSeconds,
                followTrigger: c.followTrigger
            )
        }

        var deckEntries: [StudioWorkspace.DeckSlotEntry] = []
        for li in showDeck.layers.indices {
            for ci in 0..<showDeck.columns {
                if let clip = showDeck.clip(layer: li, column: ci),
                   let path = clip.sourcePath, !path.isEmpty {
                    deckEntries.append(StudioWorkspace.DeckSlotEntry(
                        layer: li, column: ci, path: path, name: clip.title, bpm: nil
                    ))
                }
            }
        }

        let ts = StudioWorkspace.ThemeState(
            theme: config.theme,
            foreground: config.terminal.foreground,
            background: config.terminal.background,
            selection: config.terminal.selection,
            fontFamily: config.terminal.fontFamily,
            fontSize: config.terminal.fontSize
        )

        return StudioWorkspace(
            schemaVersion: 1,
            name: name,
            activeLens: patchbayState.activeLens,
            focusedNode: focused.flatMap { snap.nodes[$0]?.name },
            bpm: masterClock.bpm,
            speed: masterClock.speed,
            seconds: masterClock.seconds,
            themeState: ts,
            nodes: nodeEntries,
            wires: wires,
            patches: patches.patches,
            macros: macros,
            groups: groups,
            cues: cues,
            deckSlots: deckEntries,
            moodboard: moodboard,
            timeline: timeline
        )
    }

    @discardableResult
    func saveWorkspace(to path: String, embedOverride: Bool? = nil, overwrite: Bool = true) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if !overwrite && FileManager.default.fileExists(atPath: expanded) {
            throw CommandError("file already exists: \(expanded); pass --force true to overwrite")
        }
        let url = URL(fileURLWithPath: expanded)
        let title = url.deletingPathExtension().deletingPathExtension().lastPathComponent
        let ws = captureWorkspace(name: title.isEmpty ? "Workspace" : title)
        let shouldEmbed = embedOverride ?? (config.boardAssetMode == "embed")
        let toml = ws.serialize(embedBoardAssets: shouldEmbed)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try toml.write(to: url, atomically: true, encoding: .utf8)
        patchbayState.logCommand("krm studio save \(url.path)")
        return url.path
    }

    @discardableResult
    func saveAutomaticWorkspaceBackup() throws -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("Krama", isDirectory: true)
            .appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int((Date().timeIntervalSince1970 * 1000.0).rounded())
        let url = dir.appendingPathComponent("autosave-\(stamp)-\(UUID().uuidString.prefix(8)).studio.toml")
        let toml = captureWorkspace(name: "Autosave").serialize()
        try toml.write(to: url, atomically: true, encoding: .utf8)
        StudioWorkspace.pruneAutomaticBackups(in: dir)
        return url
    }

    private func clearWorkspaceForReload() {
        isReloadingWorkspace = true
        defer { isReloadingWorkspace = false }

        for g in patchbayState.groups {
            if let gName = graph.snapshot.nodes[g.id]?.name {
                _ = try? ungroupNode(named: gName)
            }
        }
        let ids = Array(panes.keys) + Array(editors.keys)
        for id in ids {
            if let name = graph.snapshot.nodes[id]?.name {
                try? remove(named: name)
            }
        }
        for clip in deckClips.values {
            clip.stop()
        }
        deckClips.removeAll()
        showDeck.clips.removeAll()
        patches = PatchTable()
        macros = [:]
        cueStack = CueStackState()
        paneCounter = 0
        patchbayState.bypassed.removeAll()
        patchbayState.frozen.removeAll()
        patchbayState.pinnedToGlass.removeAll()
        patchbayState.exposedParams.removeAll()
        patchbayState.positions.removeAll()
        patchbayState.groups.removeAll()
        patchbayState.activeGroupID = nil
        moodboard = MoodboardState()
    }

    @discardableResult
    func loadWorkspace(from path: String) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let text = try String(contentsOf: url, encoding: .utf8)
        let ws = try StudioWorkspace(toml: text, baseURL: url)
        patchbayState.logCommand("krm studio load \(url.path)")
        return try loadWorkspace(ws)
    }

    @discardableResult
    func newWorkspace(template templateName: String, outPath: String? = nil) throws -> String {
        let norm = templateName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let kind = StudioWorkspace.TemplateKind(rawValue: norm) else {
            let valid = StudioWorkspace.TemplateKind.allCases.map(\.rawValue).joined(separator: ", ")
            throw CommandError("unknown studio template '\(templateName)'. Available: \(valid)")
        }
        let ws = StudioWorkspace.template(kind)
        if let outPath, !outPath.isEmpty {
            let expanded = (outPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ws.serialize().write(to: url, atomically: true, encoding: .utf8)
        }
        return try loadWorkspace(ws)
    }

    @discardableResult
    func loadWorkspace(_ ws: StudioWorkspace) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot load workspace while Show Mode is active")
        }
        var backupURL: URL?
        if !panes.isEmpty || !editors.isEmpty || !graph.snapshot.nodes.isEmpty {
            do {
                backupURL = try saveAutomaticWorkspaceBackup()
            } catch {
                throw CommandError("refusing to clear workspace: automatic backup failed (\(error.localizedDescription))")
            }
        }
        clearWorkspaceForReload()
        if let backupURL {
            patchbayState.logCommand("# workspace backup saved: \(backupURL.path)")
        }

        if let ts = ws.themeState {
            onWorkspaceThemeLoaded?(ts)
        }
        masterClock.bpm = ws.bpm
        masterClock.speed = ws.speed
        masterClock.seek(seconds: ws.seconds)
        macros = ws.macros

        var skippedNodes: [String] = []
        func recordSkippedNode(_ entry: StudioWorkspace.NodeEntry, reason: String) {
            skippedNodes.append("\(entry.name) (\(entry.kind))")
            patchbayState.logCommand("# workspace restore skipped '\(entry.name)' (\(entry.kind)): \(reason)")
        }

        for entry in ws.nodes {
            do {
            let createdName: String
            switch entry.kind {
            case "terminal":
                createdName = try openTerminalPane(
                    requestedName: entry.name,
                    directory: entry.terminalCwd,
                    scrollback: entry.terminalScrollback
                )
            case "code":
                if case .string(let file)? = entry.params["file"], !file.isEmpty, FileManager.default.isReadableFile(atPath: file) {
                    createdName = try openCode(path: file)
                } else {
                    recordSkippedNode(entry, reason: "missing or unreadable file")
                    continue
                }
            case "image", "video", "audio", "shader", "text", "markdown", "pdf", "model", "splat":
                if case .string(let file)? = entry.params["file"], !file.isEmpty, FileManager.default.isReadableFile(atPath: file) {
                    createdName = try preview(path: file)
                } else {
                    recordSkippedNode(entry, reason: "missing or unreadable file")
                    continue
                }
            case "clip":
                if case .string(let file)? = entry.params["file"], !file.isEmpty, FileManager.default.isReadableFile(atPath: file) {
                    createdName = try openClip(path: file)
                } else {
                    recordSkippedNode(entry, reason: "missing or unreadable file")
                    continue
                }
            case "pd":
                createdName = try addPhase7Node(kind: "pd", name: entry.name)
                if let src = entry.pdSource, !src.isEmpty, let id = try? node(named: createdName) {
                    signalEngine.setPdSource(src, for: id)
                }
            case "app":
                let target: String = {
                    if case .string(let t)? = entry.params["target"], !t.isEmpty { return t }
                    if case .string(let t)? = entry.params["window"], !t.isEmpty { return t }
                    return entry.name.replacingOccurrences(of: "app:", with: "")
                }()
                createdName = try captureWindow(target: target)
            case "web":
                let target: String = {
                    if case .string(let f)? = entry.params["file"], !f.isEmpty, FileManager.default.isReadableFile(atPath: f) { return f }
                    if case .string(let u)? = entry.params["url"], !u.isEmpty { return u }
                    return "krama://welcome"
                }()
                createdName = try openWeb(target: target, name: entry.name)
            case "camera-in":
                let dev = entry.params["device"].flatMap { if case .string(let s) = $0 { return s }; return nil } ?? "Auto"
                createdName = try openCameraIn(device: dev, name: entry.name)
            case "syphon-in":
                let srv = entry.params["server"].flatMap { if case .string(let s) = $0 { return s }; return nil } ?? ""
                createdName = try openSyphonIn(server: srv)
            case "syphon-out":
                let srv = entry.params["server"].flatMap { if case .string(let s) = $0 { return s }; return nil } ?? ""
                createdName = try openSyphonOut(serverName: srv)
            case "ndi-in":
                let src = entry.params["source"].flatMap { if case .string(let s) = $0 { return s }; return nil } ?? ""
                createdName = try openNDIIn(source: src)
            case "ndi-out":
                let srv = entry.params["stream"].flatMap { if case .string(let s) = $0 { return s }; return nil } ?? ""
                createdName = try openNDIOut(streamName: srv)
            case "output":
                let target = entry.params["display"].flatMap { if case .string(let s) = $0 { return s }; return nil }
                    ?? entry.params["target"].flatMap { if case .string(let s) = $0 { return s }; return nil }
                    ?? "window"
                createdName = try openOutput(target: target)
            default:
                createdName = try addPhase7Node(kind: entry.kind, name: entry.name)
            }

            if createdName != entry.name, (try? node(named: entry.name)) == nil {
                try? rename(createdName, to: entry.name)
            }
            guard let id = (try? node(named: entry.name)) ?? (try? node(named: createdName)) else { continue }

            let orderedParams = entry.params.sorted { lhs, rhs in
                func priority(_ key: String) -> Int {
                    if key == "shape" || key == "type" { return 0 }
                    if key == "sphere_type" || key == "min" || key == "max" { return 1 }
                    return 2
                }
                let p1 = priority(lhs.key), p2 = priority(rhs.key)
                if p1 != p2 { return p1 < p2 }
                return lhs.key < rhs.key
            }
            for (k, v) in orderedParams where k != "file" && k != "target" {
                let text: String = switch v {
                case .string(let s): s
                case .float(let f): String(f)
                case .int(let i): String(i)
                case .bool(let b): b ? "true" : "false"
                }
                _ = try? edit(entry.name, k, text)
            }
            if entry.kind == "pd", case .string(let file)? = entry.params["file"], !file.isEmpty {
                try? graph.setParam(id, "file", .string(file))
            }
            if entry.bypassed { patchbayState.bypassed.insert(id) }
            if entry.frozen { patchbayState.frozen.insert(id) }
            if entry.pinned { patchbayState.pinnedToGlass.insert(id) }
            if !entry.exposedParams.isEmpty { patchbayState.exposedParams[id] = entry.exposedParams }
            if let wp = entry.workbenchPosition { patchbayState.setPosition(wp, for: id, lens: .workbench) }
            if let pp = entry.patchbayPosition { patchbayState.setPosition(pp, for: id, lens: .patchbay) }
            } catch {
                recordSkippedNode(entry, reason: error.localizedDescription)
            }
        }
        if !skippedNodes.isEmpty {
            showModeNotice = "Skipped \(skippedNodes.count) missing node(s): \(skippedNodes.joined(separator: ", "))"
        }

        for w in ws.wires {
            if let fromID = try? node(named: w.from), let toID = try? node(named: w.to) {
                try? graph.connect(fromID, w.fromPort, to: toID, w.toPort)
            }
        }
        for p in ws.patches {
            patches.add(p)
        }
        for g in ws.groups {
            let ids = g.members.compactMap { try? node(named: $0) }
            if !ids.isEmpty {
                _ = try? createGroupNode(name: g.name, members: ids)
            }
        }
        let restoredCues = ws.cues.map {
            CueItem(number: $0.number, name: $0.name, fadeSeconds: $0.fadeSeconds, targets: $0.targets,
                    deckColumn: $0.deckColumn, autoFollowSeconds: $0.autoFollowSeconds, followTrigger: $0.followTrigger)
        }
        cueStack = CueStackState(cues: restoredCues)

        for slot in ws.deckSlots where FileManager.default.isReadableFile(atPath: slot.path) {
            _ = try? deckAssignFile(layer: slot.layer, column: slot.column, path: slot.path)
        }

        if let fName = ws.focusedNode, let fid = try? node(named: fName) {
            focused = fid
        }
        moodboard = ws.moodboard
        timeline = ws.timeline
        syncTimelineNodes()
        evaluateSignalNodes()
        onWorkspaceLensLoaded?(ws.activeLens)
        needsPresent = true
        onPatchbayChanged?()
        return ws.name
    }
}

extension AppDelegate {
    @objc func saveWorkspaceDialog(_ sender: Any?) {
        guard let view else { return }
        let panel = NSSavePanel()
        panel.title = "Save Krama Workspace"
        panel.nameFieldStringValue = "workspace.studio.toml"
        panel.allowedContentTypes = [UTType(filenameExtension: "toml") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = try? view.saveWorkspace(to: url.path)
        refreshPatchbay()
    }

    @objc func openWorkspaceDialog(_ sender: Any?) {
        guard let view else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Krama Workspace (.studio.toml)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "toml") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try view.loadWorkspace(from: url.path)
        } catch {
            showWorkspaceLoadError(error, path: url.path, view: view)
            return
        }
        refreshInspector()
        refreshStudio()
        refreshPatchbay()
        refreshDeck()
    }

    func showWorkspaceLoadError(_ error: Error, path: String, view: CanvasView) {
        let message: String
        if let ce = error as? CommandError {
            message = ce.message
        } else {
            message = error.localizedDescription
        }
        view.patchbayState.logCommand("Open Workspace failed (\(URL(fileURLWithPath: path).lastPathComponent)): \(message)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could Not Open Workspace"
        alert.informativeText = "\(URL(fileURLWithPath: path).lastPathComponent): \(message)"
        alert.addButton(withTitle: "OK")
        if let window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }
    @objc func switchToWorkbenchLens(_ sender: Any?) { switchLens(.workbench) }
    @objc func switchToPatchbayLens(_ sender: Any?) { switchLens(.patchbay) }
    @objc func switchToBoardLens(_ sender: Any?) { switchLens(.board) }
    @objc func switchToStage3DLens(_ sender: Any?) { switchLens(.stage3d) }

    func switchLens(_ lens: KramaLens) {
        guard let view, let content else { return }
        switch lens {
        case .workbench:
            lastPrimaryLens = .workbench
            window?.endEditing(for: nil)
            view.patchbayState.activeLens = .workbench
            content.showsPatchbay = false
            content.showsBoard = false
            content.showsStage = false
            view.syncWorkbenchEditorVisibility()
            view.fitToView()
            view.needsPresent = true
            window?.makeFirstResponder(view)
            window?.invalidateCursorRects(for: view)
        case .patchbay:
            lastPrimaryLens = .patchbay
            for case let web as WebNode in view.panes.values {
                web.paneView.captureThumbnailSnapshot()
            }
            view.patchbayState.activeLens = .patchbay
            view.syncWorkbenchEditorVisibility()
            refreshPatchbay()
            content.showsBoard = false
            content.showsStage = false
            content.showsPatchbay = true
            window?.makeFirstResponder(content.patchbay)
            window?.invalidateCursorRects(for: view)
        case .board:
            view.patchbayState.activeLens = .board
            view.syncWorkbenchEditorVisibility()
            refreshBoard()
            content.showsPatchbay = false
            content.showsStage = false
            content.showsBoard = true
            window?.makeFirstResponder(content.board)
            window?.invalidateCursorRects(for: view)
        case .showDeck:
            if content.deck.isHidden { toggleShowDeck(nil) }
            view.patchbayState.activeLens = .showDeck
        case .vault:
            if content.left.isHidden {
                setLeftPanel(open: true, focusSearch: false)
            }
            content.left.setBrowserTab(.vault)
            refreshVault()
            view.patchbayState.activeLens = .vault
        case .stage3d:
            lastPrimaryLens = .stage3d
            window?.endEditing(for: nil)
            if stage3DCamera.turntable {
                stage3DCamera = view.stage3DLiveCamera
                stage3DLastFrameTime = CACurrentMediaTime()
            }
            view.patchbayState.activeLens = .stage3d
            view.syncWorkbenchEditorVisibility()
            content.showsPatchbay = false
            content.showsBoard = false
            content.showsStage = true
            let allStageIDs = stage3DAllSelectableIDs(in: view)
            let validStageIDs = Set(allStageIDs)
            if stage3DModel.selectedModelIDs.isEmpty {
                if let fid = view.focused, validStageIDs.contains(fid) {
                    stage3DModel.selectedModelIDs = [fid]
                    stage3DModel.activeModelID = fid
                } else if let first = allStageIDs.first {
                    stage3DModel.selectedModelIDs = [first]
                    stage3DModel.activeModelID = first
                }
            }
            refreshStage3D()
            if let stageHost = stage3DHost {
                window?.makeFirstResponder(stageHost.viewport)
            }
            window?.invalidateCursorRects(for: view)
        }
        refreshPatchbayTimer()
        refreshStage3DTimer()
        refreshStudio()
        refreshPatchbay()
        refreshBoard()
        refreshStage3D()
    }

    func wireStage3DCallbacks(_ view: CanvasView) {
        stage3DModel.onSelectModel = { [weak self, weak view] id, additive in
            guard let self, let view,
                  (view.panes[id] is Model3DNode || view.panes[id] is SplatNode || view.panes[id] is Camera3DNode || view.panes[id] is Light3DNode) else { return }
            if additive {
                if self.stage3DModel.selectedModelIDs.contains(id) {
                    self.stage3DModel.selectedModelIDs.remove(id)
                    if self.stage3DModel.activeModelID == id {
                        self.stage3DModel.activeModelID = self.stage3DModel.selectedModelIDs.first
                    }
                } else {
                    self.stage3DModel.selectedModelIDs.insert(id)
                    self.stage3DModel.activeModelID = id
                }
            } else {
                self.stage3DModel.selectedModelIDs = [id]
                self.stage3DModel.activeModelID = id
            }
            if let primary = self.stage3DModel.activeModelID, let name = view.nodeName(primary) {
                view.selectPane(named: name)
            }
            self.refreshStage3D()
            self.refreshInspector()
            self.refreshStudio()
        }
        stage3DModel.onPickAtPoint = { [weak self, weak view] normPoint, additive, clearOnMiss in
            guard let self, let view, let stageHost = self.stage3DHost else { return false }
            let models = self.stage3DNodes(in: view).filter { !self.stage3DModel.hiddenModelIDs.contains($0.id) }
            let raymarches = self.stage3DRaymarches(in: view).filter { $0.visible && !self.stage3DModel.hiddenModelIDs.contains($0.id) }
            let helpers = self.stage3DSceneHelpers(in: view)
            let aspect = stageHost.viewport.viewportAspect
            let activeCam = self.activeStage3DCamera(in: view).camera
            let hit = Stage3DRenderer.pickHelper(
                atNormalizedPoint: normPoint,
                helpers: helpers,
                camera: activeCam,
                aspect: aspect
            ) ?? self.pickStage3DModel(
                at: normPoint,
                models: models,
                camera: activeCam,
                aspect: aspect,
                view: view
            ) ?? self.pickStage3DRaymarch(
                at: normPoint,
                raymarches: raymarches,
                camera: activeCam,
                aspect: aspect
            ) ?? { () -> NodeID? in
                let visibleSplats = self.stage3DSplats(in: view).filter { !self.stage3DModel.hiddenModelIDs.contains($0.id) }
                guard let firstSplat = visibleSplats.first else { return nil }
                // Ray-vs-bounding-sphere (radius 1.45 around origin) so clicking a splat directly in 3D Stage selects it.
                let ray = activeCam.unprojectRay(normalizedPoint: normPoint, aspect: aspect)
                let oc = ray.origin
                let b = simd_dot(oc, ray.dir)
                let c = simd_dot(oc, oc) - 1.45 * 1.45
                return (b * b - c) >= 0 ? firstSplat.id : nil
            }()
            if let hit {
                if additive {
                    if self.stage3DModel.selectedModelIDs.contains(hit) {
                        self.stage3DModel.selectedModelIDs.remove(hit)
                        if self.stage3DModel.activeModelID == hit {
                            self.stage3DModel.activeModelID = self.stage3DModel.selectedModelIDs.first
                        }
                    } else {
                        self.stage3DModel.selectedModelIDs.insert(hit)
                        self.stage3DModel.activeModelID = hit
                    }
                } else {
                    self.stage3DModel.selectedModelIDs = [hit]
                    self.stage3DModel.activeModelID = hit
                }
                if let primary = self.stage3DModel.activeModelID, let name = view.nodeName(primary) {
                    view.selectPane(named: name)
                }
                self.refreshStage3D()
                self.refreshInspector()
                self.refreshStudio()
                return true
            } else if clearOnMiss && !additive {
                self.stage3DModel.selectedModelIDs.removeAll()
                self.stage3DModel.activeModelID = nil
                self.refreshStage3D()
                self.refreshInspector()
                self.refreshStudio()
            }
            return false
        }
        stage3DModel.onMarqueeSelect = { [weak self, weak view] normRect, additive in
            guard let self, let view, let stageHost = self.stage3DHost else { return }
            let models = self.stage3DNodes(in: view).filter { !self.stage3DModel.hiddenModelIDs.contains($0.id) }
            let helpers = self.stage3DSceneHelpers(in: view)
            let aspect = stageHost.viewport.viewportAspect
            let activeCam = self.activeStage3DCamera(in: view).camera
            let modelHits = Stage3DRenderer.modelsInMarquee(
                normRect,
                models: models,
                camera: activeCam,
                aspect: aspect
            )
            let helperHits = Stage3DRenderer.helpersInMarquee(
                normRect,
                helpers: helpers,
                camera: activeCam,
                aspect: aspect
            )
            let hits = modelHits.union(helperHits)
            let nextSelection = additive ? self.stage3DModel.selectedModelIDs.union(hits) : hits
            if nextSelection != self.stage3DModel.selectedModelIDs {
                self.stage3DModel.selectedModelIDs = nextSelection
                if let existing = self.stage3DModel.activeModelID, nextSelection.contains(existing) {
                    // keep current primary
                } else {
                    let allIDs = self.stage3DAllSelectableIDs(in: view)
                    self.stage3DModel.activeModelID = allIDs.first(where: { nextSelection.contains($0) })
                }
                if let primary = self.stage3DModel.activeModelID, let name = view.nodeName(primary) {
                    view.selectPane(named: name)
                }
                self.refreshStage3D()
                self.refreshInspector()
                self.refreshStudio()
            }
        }
        stage3DModel.onClearSelection = { [weak self] in
            guard let self else { return }
            self.stage3DModel.selectedModelIDs.removeAll()
            self.stage3DModel.activeModelID = nil
            self.refreshStage3D()
        }
        stage3DModel.onSelectAll = { [weak self, weak view] in
            guard let self, let view else { return }
            let allIDs = self.stage3DAllSelectableIDs(in: view)
            self.stage3DModel.selectedModelIDs = Set(allIDs)
            if self.stage3DModel.activeModelID == nil { self.stage3DModel.activeModelID = allIDs.first }
            self.refreshStage3D()
        }
        stage3DModel.onToolChanged = { [weak self, weak view] in
            guard let self else { return }
            self.stage3DModel.hoveredGizmoAxis = nil
            if self.stage3DModel.tool.gizmoMode != .none,
               self.stage3DModel.selectedModelIDs.isEmpty,
               let view {
                let allIDs = self.stage3DAllSelectableIDs(in: view)
                if let fallback = self.stage3DModel.activeModelID.flatMap({ id in allIDs.contains(id) ? id : nil }) ?? allIDs.first {
                    self.stage3DModel.selectedModelIDs = [fallback]
                    self.stage3DModel.activeModelID = fallback
                    if let name = view.nodeName(fallback) { view.selectPane(named: name) }
                    self.refreshStage3D()
                    self.refreshInspector()
                    self.refreshStudio()
                }
            }
            self.stage3DNeedsRender = true
        }
        stage3DModel.onHoverGizmo = { [weak self, weak view] normPoint in
            guard let self, let view, let stageHost = self.stage3DHost else { return }
            let gizmoMode = self.stage3DModel.tool.gizmoMode
            let next: Stage3DGizmoAxis?
            if let normPoint, gizmoMode != .none, self.stage3DModel.activeGizmoAxis == nil {
                let models = self.stage3DNodes(in: view)
                let raymarches = self.stage3DRaymarches(in: view)
                let helpers = self.stage3DSceneHelpers(in: view)
                let aspect = stageHost.viewport.viewportAspect
                let activeCam = self.activeStage3DCamera(in: view).camera
                if let origin = Stage3DRenderer.gizmoOrigin(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: self.stage3DModel.selectedModelIDs) {
                    let selRad = Stage3DRenderer.gizmoSelectionRadius(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: self.stage3DModel.selectedModelIDs, origin: origin)
                    next = Stage3DRenderer.pickGizmoAxis(
                        atNormalizedPoint: normPoint,
                        origin: origin,
                        selectedRadius: selRad,
                        mode: gizmoMode,
                        camera: activeCam,
                        aspect: aspect
                    )
                } else {
                    next = nil
                }
            } else {
                next = nil
            }
            if self.stage3DModel.hoveredGizmoAxis != next {
                self.stage3DModel.hoveredGizmoAxis = next
                self.stage3DNeedsRender = true
            }
        }
        stage3DModel.onBeginTransformDrag = { [weak self, weak view] normPoint, additive in
            guard let self, let view, let stageHost = self.stage3DHost else { return nil }
            let gizmoMode = self.stage3DModel.tool.gizmoMode
            guard gizmoMode != .none else { return nil }
            let models = self.stage3DNodes(in: view).filter { !self.stage3DModel.hiddenModelIDs.contains($0.id) }
            let raymarches = self.stage3DRaymarches(in: view).filter { $0.visible && !self.stage3DModel.hiddenModelIDs.contains($0.id) }
            let helpers = self.stage3DSceneHelpers(in: view)
            let aspect = stageHost.viewport.viewportAspect
            let activeCam = self.activeStage3DCamera(in: view).camera
            if !additive,
               let origin = Stage3DRenderer.gizmoOrigin(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: self.stage3DModel.selectedModelIDs) {
                let selRad = Stage3DRenderer.gizmoSelectionRadius(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: self.stage3DModel.selectedModelIDs, origin: origin)
                if let axis = Stage3DRenderer.pickGizmoAxis(
                    atNormalizedPoint: normPoint,
                    origin: origin,
                    selectedRadius: selRad,
                    mode: gizmoMode,
                    camera: activeCam,
                    aspect: aspect
                ) {
                    self.stage3DModel.activeGizmoAxis = axis
                    self.stage3DNeedsRender = true
                    return axis
                }
            }
            if additive { return nil }
            let hit = Stage3DRenderer.pickHelper(
                atNormalizedPoint: normPoint,
                helpers: helpers,
                camera: activeCam,
                aspect: aspect
            ) ?? self.pickStage3DModel(at: normPoint, models: models, camera: activeCam, aspect: aspect, view: view)
              ?? self.pickStage3DRaymarch(at: normPoint, raymarches: raymarches, camera: activeCam, aspect: aspect)
            if let hit {
                if !self.stage3DModel.selectedModelIDs.contains(hit) {
                    self.stage3DModel.selectedModelIDs = [hit]
                    self.stage3DModel.activeModelID = hit
                    if let name = view.nodeName(hit) { view.selectPane(named: name) }
                    self.refreshStage3D()
                    self.refreshInspector()
                    self.refreshStudio()
                }
                self.stage3DModel.activeGizmoAxis = .free
                self.stage3DNeedsRender = true
                return .free
            }
            return nil
        }
        stage3DModel.onTransformDrag = { [weak self, weak view] axis, normPt, dx, dy, vpSize in
            guard let self, let view else { return }
            let sel = self.stage3DModel.selectedModelIDs
            let models = self.stage3DNodes(in: view).filter { sel.contains($0.id) }
            let raymarches = self.stage3DRaymarches(in: view).filter { sel.contains($0.id) }
            let cameras = self.stage3DCameras(in: view).filter { sel.contains($0.id) }
            let lights = self.stage3DLights(in: view).filter { sel.contains($0.id) }
            guard !models.isEmpty || !raymarches.isEmpty || !cameras.isEmpty || !lights.isEmpty else { return }
            let helpers = self.stage3DSceneHelpers(in: view)
            let origin = Stage3DRenderer.gizmoOrigin(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: sel) ?? .zero
            let selRad = Stage3DRenderer.gizmoSelectionRadius(for: models, helpers: helpers, raymarches: raymarches, selectedIDs: sel, origin: origin)
            let vpW = Double(max(vpSize.width, 1))
            let vpH = Double(max(vpSize.height, 1))
            let activeCam = self.activeStage3DCamera(in: view).camera
            switch self.stage3DModel.tool {
            case .move:
                let delta: SIMD3<Float>
                if axis == .free {
                    let basis = activeCam.cameraBasis()
                    let s = Float(activeCam.distance) * 0.0022
                    delta = (basis.right * Float(dx) - basis.up * Float(dy)) * s
                } else {
                    let amount = Stage3DRenderer.axisDragDelta(
                        axis: axis, origin: origin, selectedRadius: selRad, deltaX: dx, deltaY: dy,
                        viewportWidth: vpW, viewportHeight: vpH, camera: activeCam
                    )
                    delta = axis.unitVector * amount
                }
                for m in models { m.translateBy(delta) }
                for r in raymarches { r.translateBy(delta) }
                for c in cameras { c.translateBy(delta) }
                for l in lights { l.translateBy(delta) }
            case .rotate:
                let deg: SIMD3<Float>
                if axis == .free {
                    deg = SIMD3(Float(dy) * 0.55, Float(dx) * 0.55, 0)
                } else {
                    let angle = Stage3DRenderer.rotateDragDegrees(
                        axis: axis, origin: origin, atNormalizedPoint: normPt,
                        deltaX: dx, deltaY: dy, viewportWidth: vpW, viewportHeight: vpH,
                        camera: activeCam
                    )
                    deg = axis.unitVector * angle
                }
                for m in models { m.rotateBy(deltaDegrees: deg) }
                for r in raymarches { r.rotateBy(deltaDegrees: deg) }
                for c in cameras { c.rotateBy(deltaDegrees: deg) }
                for l in lights { l.rotateBy(deltaDegrees: deg) }
            case .scale:
                if axis == .free {
                    let factor = exp((dx - dy) * 0.008)
                    for m in models { m.scaleUniformlyBy(factor: factor) }
                    for r in raymarches { r.scaleUniformlyBy(factor: factor) }
                    for c in cameras { c.scaleUniformlyBy(factor: factor) }
                    for l in lights { l.scaleUniformlyBy(factor: factor) }
                } else {
                    let amount = Stage3DRenderer.axisDragDelta(
                        axis: axis, origin: origin, selectedRadius: selRad, deltaX: dx, deltaY: dy,
                        viewportWidth: vpW, viewportHeight: vpH, camera: activeCam
                    )
                    let factor = exp(Double(amount) * 0.85)
                    for m in models { m.scaleAxis(axis.rawValue, factor: factor) }
                    for r in raymarches { r.scaleAxis(axis.rawValue, factor: factor) }
                    for c in cameras { c.scaleAxis(axis.rawValue, factor: factor) }
                    for l in lights { l.scaleAxis(axis.rawValue, factor: factor) }
                }
            default:
                return
            }
            if let activeID = self.stage3DModel.activeModelID ?? models.first?.id ?? raymarches.first?.id ?? cameras.first?.id ?? lights.first?.id,
               let activePane = view.panes[activeID],
               let ins = self.inspectorModel,
               view.focused == activeID {
                let syncKeys = [
                    "pos_x", "pos_y", "pos_z", "target_x", "target_y", "target_z",
                    "rot_x", "rot_y", "rot_z", "scale", "scale_x", "scale_y", "scale_z",
                    "yaw", "pitch", "distance", "roll", "fov", "ortho_scale",
                    "intensity", "radius", "angle_inner", "angle_outer"
                ]
                for key in syncKeys {
                    if let val = activePane.paramValue(key) {
                        ins.values[key] = val
                    }
                }
            }
            self.stage3DNeedsRender = true
            view.needsPresent = true
        }
        stage3DModel.onEndTransformDrag = { [weak self, weak view] in
            guard let self, let view else { return }
            self.stage3DModel.activeGizmoAxis = nil
            let sel = self.stage3DModel.selectedModelIDs
            let transformKeys = [
                "pos_x", "pos_y", "pos_z", "target_x", "target_y", "target_z",
                "rot_x", "rot_y", "rot_z", "scale", "scale_x", "scale_y", "scale_z",
                "yaw", "pitch", "distance", "roll", "fov", "ortho_scale",
                "intensity", "radius", "angle_inner", "angle_outer"
            ]
            for id in sel {
                guard let pane = view.panes[id],
                      (pane is Model3DNode || pane is RaymarchNode || pane is Camera3DNode || pane is Light3DNode) else { continue }
                for key in transformKeys {
                    if let val = pane.paramValue(key) {
                        try? view.graph.setParam(id, key, val)
                    }
                }
            }
            self.stage3DNeedsRender = true
            view.needsPresent = true
            self.refreshInspector()
        }
        stage3DModel.onOpenModelFile = { [weak self, weak view] in
            guard let self, let view else { return }
            view.addPatchbayMenuNode("model")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.refreshStage3D()
            }
        }
        stage3DModel.onDropModelFiles = { [weak self, weak view] urls in
            guard let self, let view, !view.showModeState.isActive else { return false }
            var addedIDs: [NodeID] = []
            for url in urls {
                if let name = try? view.preview(path: url.path) {
                    view.selectPane(named: name)
                    if let id = try? view.node(named: name) {
                        addedIDs.append(id)
                    }
                }
            }
            if !addedIDs.isEmpty {
                self.stage3DModel.selectedModelIDs = Set(addedIDs)
                self.stage3DModel.activeModelID = addedIDs.last
                let models = self.stage3DNodes(in: view)
                self.frameStage3DCamera(models: models, onlySelected: false)
                self.refreshStage3D()
                self.refreshInspector()
                self.refreshPatchbay()
                self.refreshStudio()
            }
            return !addedIDs.isEmpty
        }
        stage3DModel.onOrbit = { [weak self, weak view] dYaw, dPitch in
            guard let self else { return }
            if let view, let camNode = self.activeStage3DCamera(in: view).node {
                camNode.orbitBy(deltaYaw: dYaw, deltaPitch: dPitch)
                self.syncCameraNodeToGraphAndInspector(camNode, in: view)
            } else {
                self.stage3DCamera.orbitBy(deltaYaw: dYaw, deltaPitch: dPitch)
                if let view {
                    view.stage3DLiveCamera = self.stage3DCamera
                    view.stage3DLiveCameraRevision &+= 1
                    view.needsPresent = true
                }
            }
            self.stage3DNeedsRender = true
        }
        stage3DModel.onPan = { [weak self, weak view] dx, dy in
            guard let self else { return }
            if let view, let camNode = self.activeStage3DCamera(in: view).node {
                camNode.panBy(deltaX: dx, deltaY: dy)
                self.syncCameraNodeToGraphAndInspector(camNode, in: view)
            } else {
                self.stage3DCamera.panBy(deltaX: dx, deltaY: dy)
                if let view {
                    view.stage3DLiveCamera = self.stage3DCamera
                    view.stage3DLiveCameraRevision &+= 1
                    view.needsPresent = true
                }
            }
            self.stage3DNeedsRender = true
        }
        stage3DModel.onZoom = { [weak self, weak view] delta in
            guard let self else { return }
            if let view, let camNode = self.activeStage3DCamera(in: view).node {
                camNode.zoomBy(delta: delta)
                self.syncCameraNodeToGraphAndInspector(camNode, in: view)
            } else {
                self.stage3DCamera.zoomBy(delta: delta)
                if let view {
                    view.stage3DLiveCamera = self.stage3DCamera
                    view.stage3DLiveCameraRevision &+= 1
                    view.needsPresent = true
                }
            }
            self.stage3DNeedsRender = true
        }
        stage3DModel.onFrameSelection = { [weak self, weak view] in
            guard let self, let view else { return }
            self.stage3DModel.activeViewportCameraID = nil
            let models = self.stage3DNodes(in: view)
            let helpers = self.stage3DSceneHelpers(in: view)
            self.frameStage3DCamera(models: models, helpers: helpers, onlySelected: !self.stage3DModel.selectedModelIDs.isEmpty)
            view.stage3DLiveCamera = self.stage3DCamera
            view.stage3DLiveCameraRevision &+= 1
            view.needsPresent = true
            self.stage3DNeedsRender = true
            self.refreshStage3D()
        }
        stage3DModel.onCameraPreset = { [weak self, weak view] preset in
            guard let self else { return }
            self.stage3DModel.activeViewportCameraID = nil
            self.stage3DCamera.applyPreset(preset)
            if let view {
                view.stage3DLiveCamera = self.stage3DCamera
                view.stage3DLiveCameraRevision &+= 1
                view.needsPresent = true
            }
            self.stage3DNeedsRender = true
            self.refreshStage3D()
        }
        stage3DModel.onSelectViewportCamera = { [weak self] camID in
            guard let self else { return }
            self.stage3DModel.activeViewportCameraID = camID
            self.stage3DNeedsRender = true
            self.refreshStage3D()
        }
        stage3DModel.onToggleTurntable = { [weak self, weak view] in
            guard let self else { return }
            if let view, let camNode = self.activeStage3DCamera(in: view).node {
                let next = !(camNode.paramValue("turntable") == .bool(true))
                camNode.setParam("turntable", .bool(next))
                try? view.graph.setParam(camNode.id, "turntable", .bool(next))
                if view.focused == camNode.id {
                    self.inspectorModel?.values["turntable"] = .bool(next)
                }
                view.needsPresent = true
            } else {
                self.stage3DCamera.turntable.toggle()
                if let view {
                    view.stage3DLiveCamera = self.stage3DCamera
                    view.stage3DLiveCameraRevision &+= 1
                    view.needsPresent = true
                }
            }
            self.stage3DLastFrameTime = CACurrentMediaTime()
            self.stage3DNeedsRender = true
            self.refreshStage3D()
        }
        stage3DModel.onOpenStageSettings = { [weak self] in
            self?.openSettings(takeFocus: true, section: .stage3d)
        }
        stage3DModel.onFocusViewport = { [weak self] in
            if let vp = self?.stage3DHost?.viewport {
                self?.window?.makeFirstResponder(vp)
            }
        }
        stage3DModel.onToggleVisibility = { [weak self] id in
            guard let self else { return }
            if self.stage3DModel.hiddenModelIDs.contains(id) {
                self.stage3DModel.hiddenModelIDs.remove(id)
            } else {
                self.stage3DModel.hiddenModelIDs.insert(id)
            }
            self.stage3DNeedsRender = true
            self.refreshStage3D()
        }
        stage3DModel.onDeleteModels = { [weak self, weak view] ids in
            guard let self, let view, !ids.isEmpty else { return }
            for id in ids {
                self.stage3DModel.selectedModelIDs.remove(id)
                self.stage3DModel.hiddenModelIDs.remove(id)
                if self.stage3DModel.activeModelID == id {
                    self.stage3DModel.activeModelID = nil
                }
                view.deleteFromPatchbay(id)
            }
            let remaining = self.stage3DAllSelectableIDs(in: view)
            if self.stage3DModel.selectedModelIDs.isEmpty, let next = remaining.first {
                self.stage3DModel.selectedModelIDs = [next]
                self.stage3DModel.activeModelID = next
                if let name = view.nodeName(next) { view.selectPane(named: name) }
            }
            self.stage3DNeedsRender = true
            self.refreshStage3D()
            self.refreshInspector()
            self.refreshPatchbay()
            self.refreshStudio()
        }
        stage3DModel.onFourViewChanged = { [weak self] in
            self?.stage3DNeedsRender = true
        }
        stage3DModel.onToggleSatinBloom = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageBloom.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onSetTonemapMode = { [weak self, weak view] mode in
            guard let self, let view,
                  let matched = KramaConfig.stageTonemappingModes.first(where: { $0.caseInsensitiveCompare(mode) == .orderedSame }) else { return }
            var nextCfg = view.config
            nextCfg.stageTonemapping = matched
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinShadows = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinShadows.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinIBL = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinIBL.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinFloor = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinFloor.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinSSAO = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinSSAO.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinDoF = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinDoF.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onToggleSatinSkybox = { [weak self, weak view] in
            guard let self, let view else { return }
            var nextCfg = view.config
            nextCfg.stageSatinSkybox.toggle()
            self.stage3DNeedsRender = true
            self.applyNewConfig(nextCfg, saveToFile: true)
        }
        stage3DModel.onAddSpatialNode = { [weak self, weak view] kind in
            guard let self, let view else { return }
            if let name = try? view.addPhase7Node(kind: kind) {
                view.selectPane(named: name)
                if let id = try? view.node(named: name) {
                    self.stage3DModel.selectedModelIDs = [id]
                    self.stage3DModel.activeModelID = id
                }
                self.stage3DNeedsRender = true
                self.refreshStage3D()
                self.refreshInspector()
                self.refreshPatchbay()
                self.refreshStudio()
            }
        }
        stage3DModel.onRunCommand = { [weak self, weak view] raw in
            guard let self, let view else { return "" }
            return self.executeStage3DCommand(raw, in: view)
        }
        stage3DHost?.viewport.onDrawDrawable = { [weak self] drawable in
            self?.renderStage3DViewport(drawable: drawable)
        }
    }

    private func executeStage3DCommand(_ raw: String, in view: CanvasView) -> String {
        let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let verb = parts.first?.lowercased() else { return "" }
        let sel = stage3DModel.selectedModelIDs
        let selected = stage3DNodes(in: view).filter { sel.contains($0.id) }
        let selectedCameras = stage3DCameras(in: view).filter { sel.contains($0.id) }
        let selectedLights = stage3DLights(in: view).filter { sel.contains($0.id) }
        let hasAnySelection = !selected.isEmpty || !selectedCameras.isEmpty || !selectedLights.isEmpty
        switch verb {
        case "add", "new":
            let kind = parts.count > 1 ? parts[1].lowercased() : "shape3d"
            do {
                let name = try view.addPhase7Node(kind: kind, name: parts.count > 2 ? parts[2] : nil)
                view.selectPane(named: name)
                if let id = try? view.node(named: name) {
                    stage3DModel.selectedModelIDs = [id]
                    stage3DModel.activeModelID = id
                }
                stage3DNeedsRender = true
                refreshStage3D(); refreshInspector(); refreshPatchbay(); refreshStudio()
                return "added \(name)"
            } catch { return "err: \(error)" }
        case "move", "translate":
            guard hasAnySelection else { return "select a 3D object first" }
            let parseFiniteFloat: (String) -> Float? = { Float($0).flatMap { $0.isFinite ? $0 : nil } }
            let dx = parts.count > 1 ? (parseFiniteFloat(parts[1]) ?? 0) : 0
            let dy = parts.count > 2 ? (parseFiniteFloat(parts[2]) ?? 0) : 0
            let dz = parts.count > 3 ? (parseFiniteFloat(parts[3]) ?? 0) : 0
            let d = SIMD3(dx, dy, dz)
            for m in selected {
                m.translateBy(d)
                for k in ["pos_x", "pos_y", "pos_z"] { if let v = m.paramValue(k) { try? view.graph.setParam(m.id, k, v) } }
            }
            for c in selectedCameras {
                c.translateBy(d)
                for k in ["pos_x", "pos_y", "pos_z", "target_x", "target_y", "target_z"] { if let v = c.paramValue(k) { try? view.graph.setParam(c.id, k, v) } }
            }
            for l in selectedLights {
                l.translateBy(d)
                for k in ["pos_x", "pos_y", "pos_z"] { if let v = l.paramValue(k) { try? view.graph.setParam(l.id, k, v) } }
            }
            stage3DNeedsRender = true; refreshInspector()
            return String(format: "moved (%g, %g, %g)", dx, dy, dz)
        case "rotate", "rot":
            guard hasAnySelection else { return "select a 3D object first" }
            let parseFiniteFloat: (String) -> Float? = { Float($0).flatMap { $0.isFinite ? $0 : nil } }
            let rx = parts.count > 1 ? (parseFiniteFloat(parts[1]) ?? 0) : 0
            let ry = parts.count > 2 ? (parseFiniteFloat(parts[2]) ?? 0) : 0
            let rz = parts.count > 3 ? (parseFiniteFloat(parts[3]) ?? 0) : 0
            let deg = SIMD3(rx, ry, rz)
            for m in selected {
                m.rotateBy(deltaDegrees: deg)
                for k in ["rot_x", "rot_y", "rot_z"] { if let v = m.paramValue(k) { try? view.graph.setParam(m.id, k, v) } }
            }
            for c in selectedCameras {
                c.rotateBy(deltaDegrees: deg)
                for k in ["yaw", "pitch", "roll", "target_x", "target_y", "target_z"] { if let v = c.paramValue(k) { try? view.graph.setParam(c.id, k, v) } }
            }
            for l in selectedLights {
                l.rotateBy(deltaDegrees: deg)
                for k in ["target_x", "target_y", "target_z"] { if let v = l.paramValue(k) { try? view.graph.setParam(l.id, k, v) } }
            }
            stage3DNeedsRender = true; refreshInspector()
            return String(format: "rotated (%g°, %g°, %g°)", rx, ry, rz)
        case "scale":
            guard hasAnySelection else { return "select a 3D object first" }
            let parseFiniteDouble: (String) -> Double? = { Double($0).flatMap { $0.isFinite ? $0 : nil } }
            let sx = parts.count > 1 ? max(0.001, parseFiniteDouble(parts[1]) ?? 1) : 1
            let sy = parts.count > 2 ? max(0.001, parseFiniteDouble(parts[2]) ?? sx) : sx
            let sz = parts.count > 3 ? max(0.001, parseFiniteDouble(parts[3]) ?? sx) : sx
            for m in selected {
                m.setParam("scale_x", .float(sx)); m.setParam("scale_y", .float(sy)); m.setParam("scale_z", .float(sz))
                for k in ["scale_x", "scale_y", "scale_z"] { if let v = m.paramValue(k) { try? view.graph.setParam(m.id, k, v) } }
            }
            for c in selectedCameras {
                c.scaleUniformlyBy(factor: sx)
                for k in ["fov", "ortho_scale"] { if let v = c.paramValue(k) { try? view.graph.setParam(c.id, k, v) } }
            }
            for l in selectedLights {
                l.scaleUniformlyBy(factor: sx)
                for k in ["intensity", "radius", "angle_inner", "angle_outer"] { if let v = l.paramValue(k) { try? view.graph.setParam(l.id, k, v) } }
            }
            stage3DNeedsRender = true; refreshInspector()
            return String(format: "scaled (%g, %g, %g)", sx, sy, sz)
        case "4view", "quad", "fourview":
            stage3DModel.fourView.toggle()
            return stage3DModel.fourView ? "four-view on" : "single view"
        case "frame", "f":
            frameStage3DCamera(models: stage3DNodes(in: view), helpers: stage3DSceneHelpers(in: view), onlySelected: !stage3DModel.selectedModelIDs.isEmpty)
            stage3DNeedsRender = true; refreshStage3D()
            return "framed"
        case "pass":
            guard parts.count > 1 else { return "pass: \(view.config.stageRenderPass)" }
            let p = parts[1].lowercased()
            guard KramaConfig.stageRenderPasses.contains(p) else { return "passes: \(KramaConfig.stageRenderPasses.joined(separator: ", "))" }
            var nextCfg = view.config
            nextCfg.stageRenderPass = p
            view.apply(nextCfg)
            stage3DNeedsRender = true; refreshStage3D()
            return "pass -> \(p)"
        case "bloom":
            var nextCfg = view.config
            nextCfg.stageBloom.toggle()
            stage3DNeedsRender = true
            applyNewConfig(nextCfg, saveToFile: true)
            return nextCfg.stageBloom ? "bloom on" : "bloom off"
        case "tonemap", "tonemapping":
            guard parts.count > 1 else { return "tonemap: \(view.config.stageTonemapping)" }
            guard let matched = KramaConfig.stageTonemappingModes.first(where: { $0.caseInsensitiveCompare(parts[1]) == .orderedSame }) else {
                return "tonemap: \(KramaConfig.stageTonemappingModes.joined(separator: ", "))"
            }
            var nextCfg = view.config
            nextCfg.stageTonemapping = matched
            stage3DNeedsRender = true
            applyNewConfig(nextCfg, saveToFile: true)
            return "tonemap -> \(matched)"
        case "exposure":
            guard parts.count > 1, let v = Double(parts[1]), v.isFinite else {
                return String(format: "exposure: %.2f", view.config.stageExposure)
            }
            var nextCfg = view.config
            nextCfg.stageExposure = min(max(v, 0.1), 5.0)
            stage3DNeedsRender = true
            applyNewConfig(nextCfg, saveToFile: true)
            return String(format: "exposure -> %.2f", nextCfg.stageExposure)
        case "engine", "renderer":
            return "engine: satin (4x MSAA linear HDR)"
        case "capture_passes", "passes":
            if let (dirURL, paths) = try? captureStage3DPasses(in: view, directoryPath: nil) {
                return "saved \(paths.count) passes -> \(dirURL.lastPathComponent)"
            }
            return "capture failed"
        default:
            return "unknown: \(verb) (try add, move, rotate, scale, 4view, frame, pass, capture_passes)"
        }
    }

    private func captureStage3DPasses(in view: CanvasView, directoryPath: String?) throws -> (directory: URL, paths: [String: String]) {
        let dirURL: URL
        if let directoryPath, !directoryPath.isEmpty {
            dirURL = URL(fileURLWithPath: (directoryPath as NSString).expandingTildeInPath)
        } else {
            dirURL = FileManager.default.temporaryDirectory.appendingPathComponent("krama-passes-\(Int(Date().timeIntervalSince1970))")
        }
        let visible = stage3DNodes(in: view).filter { !stage3DModel.hiddenModelIDs.contains($0.id) }
        let activeCam = activeStage3DCamera(in: view).camera
        let paths = try PassNode.captureAllPasses(context: view.context, models: visible, camera: activeCam, directory: dirURL)
        return (dirURL, paths)
    }

    private func stage3DNodes(in view: CanvasView) -> [Model3DNode] {
        view.allPanes.compactMap { view.panes[$0] as? Model3DNode }
    }

    private func stage3DCameras(in view: CanvasView) -> [Camera3DNode] {
        view.allPanes.compactMap { view.panes[$0] as? Camera3DNode }
    }

    private func stage3DLights(in view: CanvasView) -> [Light3DNode] {
        view.allPanes.compactMap { view.panes[$0] as? Light3DNode }
    }

    private func stage3DSplats(in view: CanvasView) -> [SplatNode] {
        view.allPanes.compactMap { view.panes[$0] as? SplatNode }
    }

    private func stage3DRaymarches(in view: CanvasView) -> [RaymarchNode] {
        view.allPanes.compactMap { view.panes[$0] as? RaymarchNode }
    }

    private func stage3DSceneHelpers(in view: CanvasView, includeHidden: Bool = false) -> [Stage3DSceneHelper] {
        var out: [Stage3DSceneHelper] = []
        let activeViewCamID = stage3DModel.activeViewportCameraID
        for cam in stage3DCameras(in: view) {
            if !includeHidden && (stage3DModel.hiddenModelIDs.contains(cam.id) || cam.id == activeViewCamID) { continue }
            out.append(Stage3DSceneHelper(camera: cam.descriptor))
        }
        for light in stage3DLights(in: view) {
            if !includeHidden && stage3DModel.hiddenModelIDs.contains(light.id) { continue }
            out.append(Stage3DSceneHelper(light: light.descriptor))
        }
        return out
    }

    private func activeStage3DCamera(in view: CanvasView) -> (camera: Stage3DCamera, override: Camera3DDescriptor?, node: Camera3DNode?) {
        if let camID = stage3DModel.activeViewportCameraID,
           let camNode = view.panes[camID] as? Camera3DNode {
            let desc = camNode.descriptor
            return (Stage3DCamera.from(desc), desc, camNode)
        }
        return (stage3DCamera, nil, nil)
    }

    private func syncCameraNodeToGraphAndInspector(_ cam: Camera3DNode, in view: CanvasView) {
        let keys = ["yaw", "pitch", "distance", "pos_x", "pos_y", "pos_z", "target_x", "target_y", "target_z", "ortho_scale"]
        for key in keys {
            if let val = cam.paramValue(key) {
                try? view.graph.setParam(cam.id, key, val)
                if view.focused == cam.id {
                    inspectorModel?.values[key] = val
                }
            }
        }
        view.needsPresent = true
    }

    private func stage3DAllSelectableIDs(in view: CanvasView) -> [NodeID] {
        stage3DNodes(in: view).map(\.id)
            + stage3DRaymarches(in: view).map(\.id)
            + stage3DSplats(in: view).map(\.id)
            + stage3DCameras(in: view).map(\.id)
            + stage3DLights(in: view).map(\.id)
    }

    private func pickStage3DRaymarch(at normPoint: CGPoint, raymarches: [RaymarchNode], camera: Stage3DCamera, aspect: Float) -> NodeID? {
        guard !raymarches.isEmpty else { return nil }
        let ray = camera.unprojectRay(normalizedPoint: normPoint, aspect: aspect)
        var bestHit: (id: NodeID, t: Float)?
        for rm in raymarches where rm.visible {
            let oc = ray.origin - rm.worldPosition
            let r = rm.boundingRadius
            let b = simd_dot(oc, ray.dir)
            let c = simd_dot(oc, oc) - r * r
            let disc = b * b - c
            guard disc >= 0 else { continue }
            let t = max(0, -b - sqrt(disc))
            if bestHit == nil || t < bestHit!.t {
                bestHit = (rm.id, t)
            }
        }
        return bestHit?.id
    }

    private func pickStage3DModel(at normPoint: CGPoint, models: [Model3DNode], camera: Stage3DCamera? = nil, aspect: Float, view: CanvasView) -> NodeID? {
        guard !models.isEmpty else { return nil }
        let cam = camera ?? stage3DCamera
        if stage3DRenderer == nil {
            stage3DRenderer = try? Stage3DRenderer(context: view.context)
        }
        if let renderer = stage3DRenderer {
            return renderer.pickModelOnGPU(atNormalizedPoint: normPoint, models: models, camera: cam, aspect: aspect)
        }
        return Stage3DRenderer.pickModel(atNormalizedPoint: normPoint, models: models, camera: cam, aspect: aspect)
    }

    private func frameStage3DCamera(models: [Model3DNode], helpers: [Stage3DSceneHelper] = [], onlySelected: Bool) {
        let sel = stage3DModel.selectedModelIDs
        let targetModels = onlySelected ? models.filter { sel.contains($0.id) } : models
        let targetHelpers = onlySelected ? helpers.filter { sel.contains($0.id) } : helpers
        let activeModels = (targetModels.isEmpty && targetHelpers.isEmpty) ? models : targetModels
        let activeHelpers = (targetModels.isEmpty && targetHelpers.isEmpty) ? helpers : targetHelpers
        guard !activeModels.isEmpty || !activeHelpers.isEmpty else { return }
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for m in activeModels {
            let b = m.worldBoundingBox(usingTransform: true)
            minB = simd_min(minB, b.min)
            maxB = simd_max(maxB, b.max)
        }
        let pad = SIMD3<Float>(repeating: 0.75)
        for h in activeHelpers {
            minB = simd_min(minB, h.position - pad)
            maxB = simd_max(maxB, h.position + pad)
        }
        stage3DCamera.frame(boundsMin: minB, boundsMax: maxB)
    }

    func refreshStage3DTimer() {
        stage3DTimer?.invalidate()
        stage3DTimer = nil
        guard let view, let stageHost = stage3DHost else { return }
        let active = content?.showsStage == true
        if active {
            stage3DLastFrameTime = CACurrentMediaTime()
            stage3DNeedsRender = true
        }
        stageHost.viewport.setDisplayLinkActive(active, context: view.context)
    }

    func refreshStage3D() {
        guard let view else { return }
        let snapshot = view.graph.snapshot
        let models = stage3DNodes(in: view)
        let splats = stage3DSplats(in: view)
        let raymarches = stage3DRaymarches(in: view)
        let cameras = stage3DCameras(in: view)
        let lights = stage3DLights(in: view)
        let validIDs = Set(models.map(\.id) + splats.map(\.id) + raymarches.map(\.id) + cameras.map(\.id) + lights.map(\.id))
        stage3DModel.selectedModelIDs = stage3DModel.selectedModelIDs.intersection(validIDs)
        if let active = stage3DModel.activeModelID, !validIDs.contains(active) {
            stage3DModel.activeModelID = stage3DModel.selectedModelIDs.first
        }
        let primaryID = stage3DModel.activeModelID

        var items: [Stage3DModel.ModelItem] = models.compactMap { model in
            guard let rec = snapshot.nodes[model.id] else { return nil }
            let wired = snapshot.wires.filter { $0.to == model.id }.map(\.toPort).sorted()
            return Stage3DModel.ModelItem(
                id: model.id,
                itemKind: .model,
                iconName: "cube",
                name: rec.name,
                formatLabel: model.scene.formatLabel,
                subtitle: "\(model.scene.vertexCount) verts · \(model.scene.triangleCount) tris",
                triangleCount: model.scene.triangleCount,
                vertexCount: model.scene.vertexCount,
                wiredChannels: wired,
                layerNames: model.scene.layerNames,
                hidden: stage3DModel.hiddenModelIDs.contains(model.id),
                selected: stage3DModel.selectedModelIDs.contains(model.id),
                primary: model.id == primaryID
            )
        }
        items += splats.compactMap { splat in
            guard let rec = snapshot.nodes[splat.id] else { return nil }
            let count = splat.splats.count
            let countLabel = count >= 1000 ? String(format: "%.1fK splats", Double(count) / 1000.0) : "\(count) splats"
            let fileLabel = splat.url?.lastPathComponent ?? "Procedural"
            return Stage3DModel.ModelItem(
                id: splat.id,
                itemKind: .model,
                iconName: "sparkles",
                name: rec.name,
                formatLabel: "3DGS",
                subtitle: "\(fileLabel) · \(countLabel)",
                triangleCount: 0,
                vertexCount: count,
                wiredChannels: [],
                layerNames: [],
                hidden: stage3DModel.hiddenModelIDs.contains(splat.id),
                selected: stage3DModel.selectedModelIDs.contains(splat.id),
                primary: splat.id == primaryID
            )
        }
        items += raymarches.compactMap { rm in
            guard let rec = snapshot.nodes[rm.id] else { return nil }
            return Stage3DModel.ModelItem(
                id: rm.id,
                itemKind: .model,
                iconName: "circle.hexagongrid.fill",
                name: rec.name,
                formatLabel: "SDF",
                subtitle: rm.sceneKind.rawValue,
                triangleCount: 0,
                vertexCount: 0,
                wiredChannels: [],
                layerNames: [],
                hidden: stage3DModel.hiddenModelIDs.contains(rm.id),
                selected: stage3DModel.selectedModelIDs.contains(rm.id),
                primary: rm.id == primaryID
            )
        }
        items += cameras.compactMap { cam in
            guard let rec = snapshot.nodes[cam.id] else { return nil }
            let desc = cam.descriptor
            let lens = desc.projection == .perspective
                ? String(format: "%.0f° FOV", desc.fov)
                : String(format: "Ortho %.1f", desc.orthoScale)
            let wired = snapshot.wires.filter { $0.from == cam.id }.compactMap { snapshot.nodes[$0.to]?.name }.sorted()
            return Stage3DModel.ModelItem(
                id: cam.id,
                itemKind: .camera,
                iconName: "video",
                name: rec.name,
                formatLabel: "CAM",
                subtitle: "\(desc.mode.rawValue) · \(lens)",
                triangleCount: 0,
                vertexCount: 0,
                wiredChannels: wired,
                layerNames: [],
                hidden: stage3DModel.hiddenModelIDs.contains(cam.id),
                selected: stage3DModel.selectedModelIDs.contains(cam.id),
                primary: cam.id == primaryID
            )
        }
        items += lights.compactMap { light in
            guard let rec = snapshot.nodes[light.id] else { return nil }
            let desc = light.descriptor
            let icon: String = switch desc.kind {
            case .directional: "sun.max"
            case .point: "lightbulb"
            case .spot: "lamp.desk"
            }
            let wired = snapshot.wires.filter { $0.to == light.id }.map(\.toPort).sorted()
            let shadowNote = desc.castShadows ? " · Shadows" : ""
            return Stage3DModel.ModelItem(
                id: light.id,
                itemKind: .light,
                iconName: icon,
                name: rec.name,
                formatLabel: desc.kind.rawValue.prefix(4).uppercased(),
                subtitle: String(format: "%@ · %.1f%@", desc.kind.rawValue, desc.intensity, shadowNote),
                triangleCount: 0,
                vertexCount: 0,
                wiredChannels: wired,
                layerNames: [],
                hidden: stage3DModel.hiddenModelIDs.contains(light.id),
                selected: stage3DModel.selectedModelIDs.contains(light.id),
                primary: light.id == primaryID
            )
        }
        var stageChanged = false
        let camOpts: [Stage3DModel.CameraOption] = cameras.compactMap { cam in
            guard let rec = snapshot.nodes[cam.id] else { return nil }
            let d = cam.descriptor
            let detail = d.projection == .perspective
                ? String(format: "%.0f°", d.fov)
                : String(format: "Ortho %.1f", d.orthoScale)
            return Stage3DModel.CameraOption(id: cam.id, name: rec.name, detail: detail)
        }
        if stage3DModel.cameraOptions != camOpts {
            stage3DModel.cameraOptions = camOpts
            stageChanged = true
        }
        if let activeCamID = stage3DModel.activeViewportCameraID, !camOpts.contains(where: { $0.id == activeCamID }) {
            stage3DModel.activeViewportCameraID = nil
            stageChanged = true
        }
        if stage3DModel.models != items {
            stage3DModel.models = items
            stage3DHost?.needsLayout = true
            stageChanged = true
        }
        if stage3DModel.renderPass != view.config.stageRenderPass { stage3DModel.renderPass = view.config.stageRenderPass; stageChanged = true }
        if stage3DModel.showGrid != view.config.stageShowGrid { stage3DModel.showGrid = view.config.stageShowGrid; stageChanged = true }
        if stage3DModel.showAxes != view.config.stageShowAxes { stage3DModel.showAxes = view.config.stageShowAxes; stageChanged = true }
        if stage3DModel.satinShadows != view.config.stageSatinShadows { stage3DModel.satinShadows = view.config.stageSatinShadows; stageChanged = true }
        if stage3DModel.satinIBL != view.config.stageSatinIBL { stage3DModel.satinIBL = view.config.stageSatinIBL; stageChanged = true }
        if stage3DModel.satinFloor != view.config.stageSatinFloor { stage3DModel.satinFloor = view.config.stageSatinFloor; stageChanged = true }
        if stage3DModel.satinBloom != view.config.stageBloom { stage3DModel.satinBloom = view.config.stageBloom; stageChanged = true }
        if stage3DModel.satinSSAO != view.config.stageSatinSSAO { stage3DModel.satinSSAO = view.config.stageSatinSSAO; stageChanged = true }
        if stage3DModel.satinDoF != view.config.stageSatinDoF { stage3DModel.satinDoF = view.config.stageSatinDoF; stageChanged = true }
        if stage3DModel.satinSkybox != view.config.stageSatinSkybox { stage3DModel.satinSkybox = view.config.stageSatinSkybox; stageChanged = true }
        if stage3DModel.tonemapMode != view.config.stageTonemapping { stage3DModel.tonemapMode = view.config.stageTonemapping; stageChanged = true }
        if stage3DModel.backgroundHex != view.config.stageBackground { stage3DModel.backgroundHex = view.config.stageBackground; stageChanged = true }
        if abs(stage3DModel.yaw - stage3DCamera.yaw) > 0.01 { stage3DModel.yaw = stage3DCamera.yaw }
        if abs(stage3DModel.pitch - stage3DCamera.pitch) > 0.01 { stage3DModel.pitch = stage3DCamera.pitch }
        if abs(stage3DModel.distance - stage3DCamera.distance) > 0.001 { stage3DModel.distance = stage3DCamera.distance }
        let activeTurntable = activeStage3DCamera(in: view).node?.isTurntableActive ?? stage3DCamera.turntable
        if stage3DModel.turntable != activeTurntable { stage3DModel.turntable = activeTurntable; stageChanged = true }
        if stageChanged { stage3DNeedsRender = true }
    }

    func renderStage3DViewport(drawable: CAMetalDrawable) {
        guard let view, let stageHost = stage3DHost, content?.showsStage == true else { return }
        let now = CACurrentMediaTime()
        let dt = min(max(now - stage3DLastFrameTime, 0), 0.1)
        stage3DLastFrameTime = now
        if stage3DCamera.turntable && abs(stage3DCamera.turntableSpeed) > 0.01 {
            stage3DCamera.orbitBy(deltaYaw: stage3DCamera.turntableSpeed * dt, deltaPitch: 0)
            view.stage3DLiveCamera = stage3DCamera
            view.stage3DLiveCameraRevision &+= 1
            view.needsPresent = true
            stage3DNeedsRender = true
        }
        let snapshot = view.graph.snapshot
        // Hide source meshes feeding a visible Displace3DNode or RaymarchNode so the flat original shape doesn't overlap
        let suppressedSourceIDs: Set<NodeID> = Set(snapshot.wires.compactMap { wire in
            guard wire.toPort == "geometry" else { return nil }
            if let disp = view.panes[wire.to] as? Displace3DNode,
               disp.visible, !stage3DModel.hiddenModelIDs.contains(disp.id) {
                return wire.from
            }
            if let rm = view.panes[wire.to] as? RaymarchNode,
               rm.visible, !stage3DModel.hiddenModelIDs.contains(rm.id) {
                return wire.from
            }
            return nil
        })
        let allStageModels = stage3DNodes(in: view)
        let raymarchNodes = stage3DRaymarches(in: view).filter { !stage3DModel.hiddenModelIDs.contains($0.id) }
        // Keep GeometryInputNodes (Displace3D, Clone, Array3D, Trail3D, Raymarch) synced live while editing on the 3D Stage tab
        for id in view.allPanes {
            if let geoConsumer = view.panes[id] as? GeometryInputNode, !(geoConsumer is Render3DNode) {
                var geos: [String: (scene: ModelSceneData, revision: UInt64)] = [:]
                for wire in snapshot.wires where wire.to == id {
                    if let port = snapshot.nodes[id]?.inputs.first(where: { $0.name == wire.toPort }), port.type == .geometry,
                       let provider = view.panes[wire.from] as? GeometryProvidingNode {
                        geos[wire.toPort] = (provider.outputGeometry, provider.outputGeometryRevision)
                    }
                }
                geoConsumer.setGeometryInputs(geos)
            }
        }
        let models = allStageModels.filter {
            !stage3DModel.hiddenModelIDs.contains($0.id) && !suppressedSourceIDs.contains($0.id)
        }
        let splatNodes = stage3DSplats(in: view).filter { !stage3DModel.hiddenModelIDs.contains($0.id) }
        let audioNode = view.allPanes.lazy.compactMap { view.panes[$0] as? AudioNode }.first
        for model in models {
            let matWire = snapshot.wires.first { $0.to == model.id && $0.toPort == "material" }
            model.materialOverride = matWire.flatMap { (view.panes[$0.from] as? Material3DNode)?.descriptor }
            model.pointMaterialOverride = matWire.flatMap { (view.panes[$0.from] as? PointMaterialNode)?.descriptor }
            if let disp = model as? Displace3DNode {
                disp.setAudioFFT(audioNode?.fftTexture)
            }
            if let trail = model as? Trail3DNode {
                let targetWire = snapshot.wires.first { $0.to == model.id && $0.toPort == "target" }
                if let tw = targetWire {
                    if let p = view.panes[tw.from] as? Particles3DNode {
                        trail.setTargetParticles(p)
                        trail.setTargetTransform(position: p.worldPosition)
                    } else if let m = view.panes[tw.from] as? Model3DNode {
                        trail.setTargetParticles(nil)
                        trail.setTargetTransform(position: m.worldPosition)
                    } else if let r = view.panes[tw.from] as? RaymarchNode {
                        trail.setTargetParticles(nil)
                        trail.setTargetTransform(position: r.worldPosition)
                    } else {
                        trail.setTargetParticles(nil)
                        trail.setTargetTransform(position: nil)
                    }
                } else {
                    trail.setTargetParticles(nil)
                    trail.setTargetTransform(position: nil)
                }
            }
            if let pNode = model as? Particles3DNode {
                pNode.syncMasterClock(
                    delta: view.isDeterministicClockMode ? view.masterClock.deltaSeconds : nil,
                    playing: view.masterClock.isPlaying,
                    resetRevision: view.masterClock.resetRevision
                )
            }
        }
        let allCameras = stage3DCameras(in: view)
        for cam in allCameras {
            cam.stepTurntableIfNeeded()
            view.syncCamera3DTargets(cam, id: cam.id, snapshot: snapshot)
        }
        let cameraNodes = allCameras.filter { !stage3DModel.hiddenModelIDs.contains($0.id) }
        let lightNodes = stage3DLights(in: view).filter { !stage3DModel.hiddenModelIDs.contains($0.id) }
        let envNode = view.allPanes.compactMap { view.panes[$0] as? Environment3DNode }.first
        var lightEnvRev: UInt64 = UInt64(lightNodes.count) &* 31 &+ UInt64(cameraNodes.count) &* 17 &+ UInt64(splatNodes.count) &* 43 &+ UInt64(raymarchNodes.count) &* 59
        for l in lightNodes { lightEnvRev = lightEnvRev &* 131 &+ l.stageRevision }
        for c in cameraNodes { lightEnvRev = lightEnvRev &* 131 &+ c.cameraRevision }
        for s in splatNodes { lightEnvRev = lightEnvRev &* 131 &+ s.stageRevision }
        for r in raymarchNodes { lightEnvRev = lightEnvRev &* 131 &+ r.stageRevision }
        if let envNode { lightEnvRev = lightEnvRev &* 131 &+ envNode.stageRevision &+ 7 }
        if lightEnvRev != stage3DLastLightEnvRevision {
            stage3DLastLightEnvRevision = lightEnvRev
            stage3DNeedsRender = true
        }
        let viewCam = activeStage3DCamera(in: view)
        let lights = lightNodes.map(\.descriptor)
        let helpers = cameraNodes
            .filter { $0.id != stage3DModel.activeViewportCameraID }
            .map { Stage3DSceneHelper(camera: $0.descriptor) }
            + lights.map { Stage3DSceneHelper(light: $0) }
        let environment = envNode?.descriptor
        let hasLiveModels = models.contains { $0.needsStageRender }
            || splatNodes.contains { $0.isStageAnimated }
            || raymarchNodes.contains { $0.isStageAnimated }
            || cameraNodes.contains { $0.needsRender }
        let size = stageHost.viewport.viewportPixelSize
        if stage3DRenderer == nil {
            stage3DRenderer = try? Stage3DRenderer(context: view.context)
            stage3DNeedsRender = true
        }
        guard let renderer = stage3DRenderer else { return }
        if renderer.outputTexture?.width != size.width || renderer.outputTexture?.height != size.height {
            stage3DNeedsRender = true
        }
        if stage3DModel.satinIBLReady != renderer.isSatinIBLReady {
            stage3DModel.satinIBLReady = renderer.isSatinIBLReady
            stage3DNeedsRender = true
        }
        guard stage3DNeedsRender || hasLiveModels else { return }
        stage3DNeedsRender = false

        renderer.setPixelSize(width: size.width, height: size.height)
        let accent = view.config.theme.palette(terminal: view.config.terminal, darkMode: macOSIsDark()).accent
        let satinOpts = SatinStageOptions(
            shadows: view.config.stageSatinShadows,
            ibl: view.config.stageSatinIBL,
            studioFloor: view.config.stageSatinFloor,
            showSkybox: view.config.stageSatinSkybox || (environment?.showSkybox ?? false),
            exposure: Float(view.config.stageExposure),
            tonemapMode: KramaTonemapMode.parse(view.config.stageTonemapping),
            bloom: view.config.stageBloom,
            bloomIntensity: Float(view.config.stageBloomIntensity),
            bloomThreshold: Float(view.config.stageBloomThreshold),
            bloomRadius: Float(view.config.stageBloomRadius),
            ssao: view.config.stageSatinSSAO,
            dof: view.config.stageSatinDoF,
            dofFocusDistance: viewCam.override?.resolvedFocusDistance ?? Float(viewCam.camera.distance)
        )
        stageHost.viewport.presentDrawable(
            drawable,
            context: view.context,
            encode: { cmd in
                for case let disp as Displace3DNode in models {
                    disp.stepDisplacement(on: cmd)
                }
                for case let trail as Trail3DNode in models {
                    trail.stepTrail(on: cmd)
                }
                renderer.render(
                    models: models,
                    splats: splatNodes,
                    raymarches: raymarchNodes,
                    lights: lights,
                    environment: environment,
                    helpers: helpers,
                    selectedIDs: stage3DModel.selectedModelIDs,
                    primarySelectedID: stage3DModel.activeModelID,
                    camera: viewCam.camera,
                    cameraOverride: viewCam.override,
                    gizmoMode: stage3DModel.tool.gizmoMode,
                    activeGizmoAxis: stage3DModel.activeGizmoAxis ?? stage3DModel.hoveredGizmoAxis,
                    renderPass: view.config.stageRenderPass,
                    satinOptions: satinOpts,
                    showGrid: view.config.stageShowGrid,
                    showAxes: view.config.stageShowAxes,
                    backgroundHex: view.config.stageBackground,
                    accentColor: accent,
                    fourView: stage3DModel.fourView,
                    on: cmd
                )
                return renderer.outputTexture
            },
            backgroundHex: view.config.stageBackground
        )

        if now - stage3DLastHUDTick >= 0.08 {
            stage3DLastHUDTick = now
            if abs(stage3DModel.yaw - viewCam.camera.yaw) > 0.1 { stage3DModel.yaw = viewCam.camera.yaw }
            if abs(stage3DModel.pitch - viewCam.camera.pitch) > 0.1 { stage3DModel.pitch = viewCam.camera.pitch }
            if abs(stage3DModel.distance - viewCam.camera.distance) > 0.01 { stage3DModel.distance = viewCam.camera.distance }
        }
    }

    func refreshPatchbay() {
        guard let view, let content else { return }
        view.fillPatchbay(patchbayModel)
        content.hasPinnedGlass = !patchbayModel.pinnedCards.isEmpty
    }

    func refreshBoard() {
        guard let view else { return }
        moodboardModel.state = view.moodboard
        moodboardModel.isPoppedOut = isFloatingBoardOpen
        moodboardModel.alwaysOnTop = view.config.boardAlwaysOnTop
        moodboardModel.borderless = view.config.boardBorderless
        if let fid = view.focused, let fname = view.nodeName(fid) {
            let specs = view.paramSpecs(fid)
            moodboardModel.canApplyColorToNode = specs.contains { $0.name == "start_color" || $0.name == "tint" }
            moodboardModel.focusedNodeName = fname
        } else {
            moodboardModel.canApplyColorToNode = false
            moodboardModel.focusedNodeName = ""
        }
    }

    @discardableResult
    func sendPaletteToRamp(_ colors: [String], targetRamp: String? = nil) throws -> String {
        guard let view else { throw CommandError("canvas unavailable") }
        guard let stopsString = MoodboardState.rampStopsString(fromPalette: colors) else {
            throw CommandError("no valid colors in selection to build Ramp stops")
        }
        let rampName: String
        if let targetRamp, !targetRamp.isEmpty, (try? view.node(named: targetRamp)) != nil {
            rampName = targetRamp
        } else if let fid = view.focused, view.panes[fid] is RampNode, let fname = view.nodeName(fid) {
            rampName = fname
        } else {
            rampName = try view.addPhase7Node(kind: "ramp", name: targetRamp)
        }
        _ = try view.edit(rampName, "stops", stopsString)
        view.selectPane(named: rampName)
        refreshInspector()
        refreshStudio()
        refreshPatchbay()
        return rampName
    }

    func wireMoodboardCallbacks(_ view: CanvasView) {
        moodboardModel.onAddMedia = { [weak self, weak view] paths, dropPoint in
            guard let view else { return }
            var offsetX = 0.0
            for path in paths {
                let x = dropPoint.map { Double($0.x) + offsetX }
                let y = dropPoint.map { Double($0.y) }
                let item = view.moodboard.addMedia(path: path, x: x, y: y)
                self?.moodboardModel.selectedIDs.insert(item.id)
                offsetX += 268
            }
            self?.refreshBoard()
        }
        moodboardModel.onAddSwatch = { [weak self, weak view] hex, title in
            guard let view, let item = view.moodboard.addSwatch(hex: hex, title: title) else { return }
            self?.moodboardModel.selectedIDs = [item.id]
            self?.refreshBoard()
        }
        moodboardModel.onAddNote = { [weak self, weak view] title, body in
            guard let view else { return }
            let item = view.moodboard.addNote(title: title, text: body)
            self?.moodboardModel.selectedIDs = [item.id]
            self?.refreshBoard()
        }
        moodboardModel.onUpdateNote = { [weak self, weak view] id, title, body in
            guard let view, let idx = view.moodboard.items.firstIndex(where: { $0.id == id }) else { return }
            view.moodboard.items[idx].title = title
            view.moodboard.items[idx].noteText = body
            self?.refreshBoard()
        }
        moodboardModel.onMoveItem = { [weak self, weak view] id, x, y in
            guard let view, let idx = view.moodboard.items.firstIndex(where: { $0.id == id }) else { return }
            view.moodboard.items[idx].x = x
            view.moodboard.items[idx].y = y
            view.moodboard.refreshGroupBounds()
            self?.refreshBoard()
        }
        moodboardModel.onResizeItem = { [weak self, weak view] id, w, h in
            guard let view else { return }
            view.moodboard.resizeItem(id: id, width: w, height: h)
            self?.refreshBoard()
        }
        moodboardModel.onGroupSelected = { [weak self, weak view] name, ids in
            guard let view else { return }
            _ = view.moodboard.groupItems(named: name, queries: ids)
            self?.refreshBoard()
        }
        moodboardModel.onUngroup = { [weak self, weak view] name in
            _ = view?.moodboard.ungroup(named: name)
            self?.refreshBoard()
        }
        moodboardModel.onConnectItems = { [weak self, weak view] fromID, toID, label in
            _ = view?.moodboard.connect(from: fromID, to: toID, label: label)
            self?.refreshBoard()
        }
        moodboardModel.onDisconnectConnector = { [weak self, weak view] id in
            _ = view?.moodboard.disconnect(matching: id)
            self?.refreshBoard()
        }
        moodboardModel.onSampleColors = { [weak self, weak view] id, createSwatches in
            _ = view?.moodboard.sampleItemColors(matching: id, createSwatches: createSwatches)
            self?.refreshBoard()
        }
        moodboardModel.onSendPaletteToRamp = { [weak self] hexes in
            guard let self else { return }
            _ = try? self.sendPaletteToRamp(hexes)
            if !self.isFloatingBoardOpen { self.switchLens(.workbench) }
        }
        moodboardModel.onTogglePopOut = { [weak self] in
            self?.toggleFloatingBoard()
        }
        moodboardModel.onBringFloatingToFront = { [weak self] in
            self?.bringFloatingBoardToFront()
        }
        moodboardModel.onToggleAlwaysOnTop = { [weak self, weak view] in
            guard let self, let view else { return }
            var cfg = view.config
            cfg.boardAlwaysOnTop.toggle()
            self.applyNewConfig(cfg, saveToFile: true)
            if !self.isFloatingBoardOpen && cfg.boardAlwaysOnTop {
                self.setFloatingBoardOpen(true)
            }
        }
        moodboardModel.onToggleBorderless = { [weak self, weak view] in
            guard let self, let view else { return }
            var cfg = view.config
            cfg.boardBorderless.toggle()
            self.applyNewConfig(cfg, saveToFile: true)
            if !self.isFloatingBoardOpen && cfg.boardBorderless {
                self.setFloatingBoardOpen(true)
            }
        }
        moodboardModel.onAutoArrange = { [weak self, weak view] in
            view?.moodboard.autoArrange()
            self?.refreshBoard()
        }
        moodboardModel.onRemoveSelected = { [weak self, weak view] ids in
            guard let view else { return }
            for id in ids { _ = view.moodboard.remove(matching: id) }
            self?.refreshBoard()
        }
        moodboardModel.onClear = { [weak self, weak view] in
            view?.moodboard = MoodboardState()
            self?.refreshBoard()
        }
        moodboardModel.onOpenMediaInCanvas = { [weak self, weak view] path in
            guard let view else { return }
            _ = try? view.preview(path: path)
            Task { @MainActor [weak self] in
                if self?.isFloatingBoardOpen == false {
                    self?.switchLens(.workbench)
                }
                self?.refreshInspector()
                self?.refreshStudio()
            }
        }
        moodboardModel.onApplyColorToSelectedNode = { [weak self, weak view] hex in
            guard let view, let fid = view.focused, let fname = view.nodeName(fid) else { return }
            let specs = view.paramSpecs(fid)
            let setting = specs.contains(where: { $0.name == "start_color" }) ? "start_color" : "tint"
            _ = try? view.edit(fname, setting, hex)
            self?.refreshInspector()
            self?.refreshPatchbay()
        }
        moodboardModel.onPanZoomChanged = { [weak self, weak view] panX, panY, zoom in
            guard let view else { return }
            view.moodboard.panX = panX
            view.moodboard.panY = panY
            view.moodboard.zoom = min(max(zoom, 0.25), 3.0)
            self?.refreshBoard()
        }
        moodboardModel.onFocusBoard = { [weak self] in
            self?.window?.endEditing(for: nil)
            if let boardView = self?.content?.board, self?.window?.firstResponder !== boardView {
                self?.window?.makeFirstResponder(boardView)
            }
        }
        installLensKeyMonitor()
    }

    func installLensKeyMonitor() {
        if let existing = lensKeyMonitor { NSEvent.removeMonitor(existing) }
        lensKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            guard keyCode == 51 || keyCode == 117,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                return event
            }
            let eventWindowNumber = event.window?.windowNumber
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self,
                      let eventWindowNumber,
                      self.window?.windowNumber == eventWindowNumber,
                      self.content?.palette.isHidden != false,
                      !(self.window?.firstResponder is NSTextView) else {
                    return false
                }
                if self.content?.showsBoard == true {
                    return self.moodboardModel.deleteSelection()
                }
                if self.content?.showsPatchbay == true, self.patchbayModel.editingNode == nil {
                    return self.patchbayModel.deleteSelection()
                }
                if self.content?.showsStage == true {
                    return self.stage3DModel.deleteSelection()
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    func refreshPatchbayTimer() {
        patchbayTimer?.invalidate()
        patchbayTimer = nil
        let active = (content?.showsPatchbay == true) || (content?.hasPinnedGlass == true)
        if active {
            let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshPatchbay()
                }
            }
            // `.common` keeps live node previews ticking during mouse drags and open `+ Node` menus.
            RunLoop.main.add(timer, forMode: .common)
            patchbayTimer = timer
        }
    }

    func wirePatchbayCallbacks(_ view: CanvasView) {
        view.patchbayViewportAnchor = { [weak self] in
            self?.patchbayModel.visibleCanvasCenter()
        }
        view.onPatchbayNodeCreated = { [weak self, weak view, weak content] id in
            self?.patchbayModel.selectOnly(id)
            view?.focused = id
            if let patchbayView = content?.patchbay,
               self?.patchbayModel.editingNode == nil,
               self?.window?.firstResponder !== patchbayView {
                self?.window?.makeFirstResponder(patchbayView)
            }
            self?.refreshInspector()
            self?.refreshStudio()
        }
        view.onPatchbayChanged = { [weak self] in
            self?.refreshPatchbay()
            self?.refreshPatchbayTimer()
            self?.refreshStudio()
            self?.refreshInspector()
        }
        patchbayModel.onSelectNode = { [weak self, weak view, weak content] id in
            guard let view, let name = view.nodeName(id) else { return }
            view.selectPane(named: name)
            if let patchbayView = content?.patchbay, self?.window?.firstResponder !== patchbayView {
                self?.window?.makeFirstResponder(patchbayView)
            }
            self?.refreshPatchbay()
            self?.refreshInspector()
            self?.refreshStudio()
        }
        patchbayModel.onSelectWire = { [weak self, weak content] in
            if let patchbayView = content?.patchbay, self?.window?.firstResponder !== patchbayView {
                self?.window?.makeFirstResponder(patchbayView)
            }
        }
        patchbayModel.onMoveNode = { [weak self, weak view] id, pt in
            view?.patchbayState.setPosition(pt, for: id, lens: .patchbay)
            if let idx = self?.patchbayModel.cards.firstIndex(where: { $0.id == id }) {
                self?.patchbayModel.cards[idx].position = pt
            }
        }
        patchbayModel.onConnectPorts = { [weak view] fromID, fromPort, toID, toPort in
            view?.connectFromPatchbay(from: fromID, fromPort: fromPort, to: toID, toPort: toPort)
        }
        patchbayModel.onDisconnectWire = { [weak view] wire in
            view?.disconnectFromPatchbay(wire)
        }
        patchbayModel.onHideExposedParam = { [weak self, weak view] id, param in
            view?.patchbayState.setExposedParam(param, exposed: false, on: id)
            self?.refreshPatchbay()
            self?.refreshInspector()
        }
        patchbayModel.onToggleBypass = { [weak view] id in
            guard let view else { return }
            try? view.setBypass(id, !view.patchbayState.bypassed.contains(id))
        }
        patchbayModel.onToggleFreeze = { [weak view] id in
            guard let view else { return }
            try? view.setFreeze(id, !view.patchbayState.frozen.contains(id))
        }
        patchbayModel.onTogglePin = { [weak view] id in
            guard let view else { return }
            try? view.setPinToGlass(id, !view.patchbayState.pinnedToGlass.contains(id))
        }
        patchbayModel.onDeleteNode = { [weak self, weak view] id in
            if let model = self?.patchbayModel, model.selectedNodeIDs.contains(id) || model.selectedNodeID == id {
                var remaining = model.selectedNodeIDs
                remaining.remove(id)
                model.setSelection(remaining)
            }
            view?.deleteFromPatchbay(id)
        }
        patchbayModel.onAddNode = { [weak view] kind in
            view?.addPatchbayMenuNode(kind)
        }
        patchbayModel.onDropFiles = { [weak self, weak view] urls, dropPoint in
            guard let view, !view.showModeState.isActive else { return false }
            var added = false
            for (idx, url) in urls.enumerated() {
                guard CanvasView.previewKind(for: url) != nil else { continue }
                view.pendingPatchbayDropPoint = Point2D(x: dropPoint.x + Double(idx) * 38, y: dropPoint.y + Double(idx) * 34)
                do {
                    _ = try view.preview(path: url.path)
                    added = true
                } catch {
                    // Never silently reject a shader with a compile error: show the error and open it in the code editor.
                    view.showModeNotice = (error as? CommandError)?.message ?? "\(error)"
                    if (try? view.openCode(path: url.path)) != nil {
                        added = true
                    }
                    view.needsPresent = true
                }
                view.pendingPatchbayDropPoint = nil
            }
            if added {
                self?.refreshPatchbay()
                self?.refreshInspector()
                self?.refreshStudio()
            }
            return added
        }
        patchbayModel.onOpenGroup = { [weak self, weak view] groupID in
            view?.patchbayState.activeGroupID = groupID
            self?.refreshPatchbay()
        }
        patchbayModel.onCreateGroup = { [weak view] ids in
            guard let view, !ids.isEmpty else { return }
            var members: [NodeID]
            if ids.count == 1, let id = ids.first {
                members = [id]
                for w in view.graph.snapshot.wires where w.to == id && !members.contains(w.from) {
                    members.insert(w.from, at: 0)
                }
            } else {
                members = ids
            }
            if view.pendingPatchbayDropPoint == nil {
                let positions = members.compactMap { view.patchbayState.positions[.patchbay]?[$0] }
                if !positions.isEmpty {
                    let avgX = positions.reduce(0.0) { $0 + $1.x } / Double(positions.count)
                    let avgY = positions.reduce(0.0) { $0 + $1.y } / Double(positions.count)
                    view.pendingPatchbayDropPoint = Point2D(x: avgX, y: avgY)
                }
            }
            _ = try? view.createGroupNode(members: members)
        }
        patchbayModel.onUngroup = { [weak self, weak view] id in
            guard let view,
                  let group = view.patchbayState.groups.first(where: { $0.id == id }),
                  let name = view.nodeName(id) else { return }
            let members = group.memberIDs
            if (try? view.ungroupNode(named: name)) != nil {
                let alive = Set(members.filter { view.graph.snapshot.nodes[$0] != nil })
                self?.patchbayModel.setSelection(alive, primary: members.first(where: { alive.contains($0) }))
                if let primary = self?.patchbayModel.selectedNodeID {
                    self?.patchbayModel.onSelectNode?(primary)
                }
            }
        }
        patchbayModel.onBeginInlineEdit = { [weak self, weak view] id in
            guard let view, let name = view.nodeName(id), let src = view.inlineSource(for: id) else { return }
            view.focused = id
            let shader = view.panes[id] as? ShaderNode
            // Preserve `editingDirty` when switching from another dirty node so `PatchbayView`'s
            // `.onChange(of: model.editingNode?.id)` auto-saves the outgoing draft before clearing it.
            if self?.patchbayModel.editingNode == nil || self?.patchbayModel.editingNode?.id == id {
                self?.patchbayModel.editingDirty = false
            }
            self?.patchbayModel.editingIsCompiling = false
            self?.patchbayModel.editingLastSeenRevision = (shader?.goodRevision ?? 0) + (shader?.errorRevision ?? 0)
            self?.patchbayModel.editingError = shader?.errorText
            self?.patchbayModel.editingNode = (id, name, src)
            self?.refreshInspector()
            self?.refreshPatchbay()
        }
        patchbayModel.onLiveInlineEdit = { [weak self, weak view] id, src in
            guard let view else { return }
            let err = view.liveCompileInlineSource(for: id, source: src)
            if view.panes[id] is ShaderNode {
                self?.patchbayModel.editingError = (view.panes[id] as? ShaderNode)?.errorText ?? err
            } else {
                self?.patchbayModel.editingError = err
                self?.patchbayModel.editingIsCompiling = false
            }
        }
        patchbayModel.onSaveInlineEdit = { [weak self, weak view] id, src in
            guard let view else { return false }
            do {
                try view.saveInlineSource(for: id, source: src)
                self?.patchbayModel.editingDirty = false
                if self?.patchbayModel.editingNode?.id == id, let name = self?.patchbayModel.editingNode?.name {
                    self?.patchbayModel.editingNode = (id, name, src)
                }
                if let shader = view.panes[id] as? ShaderNode {
                    self?.patchbayModel.editingError = shader.errorText
                } else {
                    self?.patchbayModel.editingError = nil
                }
                return true
            } catch {
                let msg = "Save failed: \(error.localizedDescription)"
                self?.patchbayModel.editingError = msg
                view.patchbayState.logCommand(msg)
                self?.refreshPatchbay()
                return false
            }
        }
        patchbayModel.onCloseInlineEdit = { [weak self, weak view] id, wasDirty in
            if wasDirty {
                let saved = self?.patchbayModel.editingNode?.id == id ? self?.patchbayModel.editingNode?.source : nil
                view?.revertInlineSource(for: id, savedSource: saved)
            }
            self?.patchbayModel.editingDirty = false
            self?.patchbayModel.editingIsCompiling = false
            self?.patchbayModel.editingError = nil
            self?.refreshPatchbay()
        }
        patchbayModel.onExportScript = { [weak self, weak view] in
            guard let view, let script = try? view.exportStudioScript() else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(script, forType: .string)
            view.patchbayState.logCommand("krm studio export-script  # copied to clipboard", source: "patchbay")
            self?.refreshPatchbay()
        }
        patchbayModel.onRunCommandText = { [weak self, weak view] cmd in
            guard let self, let view else { return }
            let clean = cmd.strippingControlCharacters(keepTab: true).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            self.replayLoggedCommand(clean, in: view)
            self.refreshInspector()
            self.refreshStudio()
            self.refreshPatchbay()
        }
    }

    /// Replays a `krm ...` Command Log entry directly through `CommandRegistry` without piping raw
    /// unquoted text into a terminal shell (`#18`).
    private func replayLoggedCommand(_ rawLine: String, in view: CanvasView) {
        guard let tokens = Self.tokenizeKrmCommandLine(rawLine), !tokens.isEmpty else {
            view.patchbayState.logCommand("# replay refused (invalid or non-krm command): \(rawLine)", source: "replay")
            return
        }
        var args = tokens
        if args.first == "krm" {
            args.removeFirst()
        }
        guard !args.isEmpty else { return }
        let name = args.removeFirst()
        guard let spec = registry.specs.first(where: { $0.name == name }) else {
            view.patchbayState.logCommand("# replay refused (unknown command '\(name)')", source: "replay")
            return
        }

        func coerce(_ text: String, for param: CommandParam) throws -> JSONValue {
            switch param.kind {
            case .string: return .string(text)
            case .path:
                let expanded = (text as NSString).expandingTildeInPath
                return .string(URL(fileURLWithPath: expanded).standardizedFileURL.path)
            case .number:
                guard let n = Double(text), n.isFinite else {
                    throw CommandError("\(name): '\(param.name)' must be a number, got '\(text)'", code: CommandError.invalidParams)
                }
                return .number(n)
            case .bool:
                guard text == "true" || text == "false" else {
                    throw CommandError("\(name): '\(param.name)' must be true or false, got '\(text)'", code: CommandError.invalidParams)
                }
                return .bool(text == "true")
            }
        }

        do {
            var params: [String: JSONValue] = [:]
            var words: [String] = []
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                if arg.hasPrefix("--") {
                    let key = String(arg.dropFirst(2))
                    guard let param = spec.params.first(where: { $0.name == key }) else {
                        throw CommandError("\(name): unknown option '\(arg)'", code: CommandError.invalidParams)
                    }
                    if param.kind == .bool, idx + 1 == args.count || !["true", "false"].contains(args[idx + 1]) {
                        params[key] = .bool(true)
                        idx += 1
                        continue
                    }
                    if key == "range", idx + 2 < args.count, Double(args[idx + 1]) != nil, Double(args[idx + 2]) != nil {
                        params[key] = .string(args[idx + 1] + " " + args[idx + 2])
                        idx += 3
                        continue
                    }
                    guard idx + 1 < args.count else {
                        throw CommandError("\(name): '\(arg)' needs a value", code: CommandError.invalidParams)
                    }
                    params[key] = try coerce(args[idx + 1], for: param)
                    idx += 2
                } else {
                    words.append(arg)
                    idx += 1
                }
            }
            let open = spec.params.filter { params[$0.name] == nil }
            if let first = open.first, !words.isEmpty {
                let rest = Array(open.dropFirst())
                let joinsWords = first.kind == .path || first.name == "node" || first.name == "expression"
                let reserved = joinsWords ? rest.filter(\.required).count : 0
                let take = joinsWords ? max(1, words.count - reserved) : 1
                params[first.name] = try coerce(words.prefix(take).joined(separator: " "), for: first)
                let remaining = words.dropFirst(take)
                guard remaining.count <= rest.count else {
                    throw CommandError("\(name): too many values", code: CommandError.invalidParams)
                }
                for (param, word) in zip(rest, remaining) {
                    params[param.name] = try coerce(word, for: param)
                }
            }
            let finalParams = params
            Task { @MainActor [weak self, weak view] in
                guard let self, let view else { return }
                do {
                    _ = try await self.registry.callAsync(name, finalParams)
                    view.patchbayState.logCommand(rawLine, source: "replay")
                    self.refreshInspector()
                    self.refreshStudio()
                    self.refreshPatchbay()
                    self.refreshVault()
                } catch let err as CommandError {
                    view.patchbayState.logCommand("# replay error: \(err.message)", source: "replay")
                } catch {
                    view.patchbayState.logCommand("# replay error: \(error.localizedDescription)", source: "replay")
                }
            }
        } catch let err as CommandError {
            view.patchbayState.logCommand("# replay error: \(err.message)", source: "replay")
        } catch {
            view.patchbayState.logCommand("# replay error: \(error.localizedDescription)", source: "replay")
        }
    }

    private static func tokenizeKrmCommandLine(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var quote: Character?
        var escaped = false

        for ch in trimmed {
            if escaped {
                current.append(ch)
                inToken = true
                escaped = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaped = true
                inToken = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                inToken = true
                continue
            }
            if ch == "#" && !inToken {
                break
            }
            if ch.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                    inToken = false
                }
                continue
            }
            current.append(ch)
            inToken = true
        }
        guard quote == nil, !escaped else { return nil }
        if inToken {
            tokens.append(current)
        }
        return tokens
    }

    func registerPhase7Commands(_ view: CanvasView) {
        registry.register(CommandSpec("lens", "Switch active workspace lens (workbench, patchbay, board, stage3d, vault, show_deck)",
                                      params: [CommandParam("name", .string, required: false, "workbench, patchbay, board, stage3d, vault, or show_deck (omit to inspect current)")],
                                      effect: .editsGraph)) { [weak self] args in
            if let name = args["name"]?.stringValue, !name.isEmpty {
                let target: KramaLens
                switch name.lowercased() {
                case "patchbay": target = .patchbay
                case "board", "moodboard": target = .board
                case "stage3d", "stage", "3d": target = .stage3d
                case "vault", "assets": target = .vault
                case "show_deck", "deck": target = .showDeck
                default: target = .workbench
                }
                self?.switchLens(target)
            }
            return .string(view.patchbayState.activeLens.rawValue)
        }
        registry.register(CommandSpec("bypass", "Bypass or unbypass a node (`on`, `off`, or omit to toggle)",
                                      params: [CommandParam("node", .string, "node name or @sel"),
                                               CommandParam("state", .string, required: false, "on or off")],
                                      effect: .editsGraph)) { [weak self] args in
            let id = try view.node(named: args["node"]?.stringValue ?? "@sel")
            let current = view.patchbayState.bypassed.contains(id)
            let s = (args["state"]?.stringValue ?? "").lowercased()
            let next = s.isEmpty ? !current : (s == "on" || s == "true" || s == "1")
            try view.setBypass(id, next)
            self?.refreshStudio()
            return .bool(next)
        }
        registry.register(CommandSpec("freeze", "Freeze or unfreeze a node's frame (`on`, `off`, or omit to toggle)",
                                      params: [CommandParam("node", .string, "node name or @sel"),
                                               CommandParam("state", .string, required: false, "on or off")],
                                      effect: .editsGraph)) { [weak self] args in
            let id = try view.node(named: args["node"]?.stringValue ?? "@sel")
            let current = view.patchbayState.frozen.contains(id)
            let s = (args["state"]?.stringValue ?? "").lowercased()
            let next = s.isEmpty ? !current : (s == "on" || s == "true" || s == "1")
            try view.setFreeze(id, next)
            self?.refreshStudio()
            return .bool(next)
        }
        registry.register(CommandSpec("pin", "Pin or unpin a node to Layer 3 Glass across lenses",
                                      params: [CommandParam("node", .string, "node name or @sel"),
                                               CommandParam("state", .string, required: false, "on or off")],
                                      effect: .editsGraph)) { [weak self] args in
            let id = try view.node(named: args["node"]?.stringValue ?? "@sel")
            let current = view.patchbayState.pinnedToGlass.contains(id)
            let s = (args["state"]?.stringValue ?? "").lowercased()
            let next = s.isEmpty ? !current : (s == "on" || s == "true" || s == "1")
            try view.setPinToGlass(id, next)
            self?.refreshStudio()
            return .bool(next)
        }
        let addableNodeKinds = (Array(SignalNodeEngine.signalNodeKinds) + [
            "shape2d", "shape3d", "text3d", "displace3d", "trail3d", "raymarch", "merge3d", "clone", "array3d", "particles3d", "pointmat", "cam3d", "light3d", "env3d", "mat3d", "render3d", "pass3d", "splat", "draft", "stage",
            "color", "mask", "blend", "noise", "ramp", "feedback", "transform", "level", "blur", "switch", "displace", "edge", "outline", "key", "lut", "audio-bands", "vision", "mix", "surface", "cue", "timeline", "output",
            "camera-in", "monitor", "mlx", "vision-pose", "agent", "syphon-in", "syphon-out", "ndi-in", "ndi-out",
            "shader-fs", "shader-glsl", "shader-metal",
        ]).sorted()
        registry.register(CommandSpec("node", "List or create Patchbay nodes (signal, noise, shaders, Vision, I/O, composite) (`node add <kind> [name]`)",
                                      params: [CommandParam("action", .string, "list (default) or add"),
                                               CommandParam("kind", .string, required: false, addableNodeKinds.joined(separator: ", ")),
                                               CommandParam("name", .string, required: false, "optional node name")],
                                      effect: .editsGraph)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "list").lowercased()
            if action == "list" {
                return .array(addableNodeKinds.map(JSONValue.string))
            }
            guard action == "add", let kind = args["kind"]?.stringValue, !kind.isEmpty else {
                throw CommandError("usage: krm node add <kind> [name]")
            }
            let created = try view.addPhase7Node(kind: kind, name: args["name"]?.stringValue)
            self?.refreshStudio(); self?.refreshInspector()
            return .string(created)
        }
        registry.register(CommandSpec("capture_passes", "Capture Depth, Normal, Edge, and Cryptomatte/ID AOV pass PNGs from the 3D Stage (`canvas.capture_passes`)",
                                      params: [CommandParam("dir", .string, required: false, "output directory path (defaults to temp dir)")],
                                      effect: .externalSideEffect)) { [weak self] args in
            guard let self else { throw CommandError("controller unavailable") }
            let (_, paths) = try self.captureStage3DPasses(in: view, directoryPath: args["dir"]?.stringValue)
            return .object(paths.mapValues(JSONValue.string))
        }
        registry.registerAsync(CommandSpec("draft", "Export a DraftNode technical drawing to SVG, PDF, or G-code, stream G-code to serial with --confirm, or stop an active stream",
                                           params: [CommandParam("node", .string, "DraftNode name (or @sel)"),
                                                    CommandParam("action", .string, "svg, pdf, gcode, stream, or stop"),
                                                    CommandParam("path", .string, required: false, "output file path or serial device path"),
                                                    CommandParam("port", .string, required: false, "serial device path (alias for path when streaming)"),
                                                    CommandParam("baud", .number, required: false, "serial baud rate for streaming (default 115200)"),
                                                    CommandParam("confirm", .bool, required: false, "required confirmation flag when streaming G-code to serial")],
                                           effect: .externalSideEffect)) { args in
            let nodeArg = args["node"]?.stringValue ?? "@sel"
            let action = (args["action"]?.stringValue ?? "svg").lowercased()
            let pathStr = args["path"]?.stringValue ?? ""
            let portStr = args["port"]?.stringValue ?? pathStr
            func checkedExportURL(defaultFileName: String) throws -> URL {
                if pathStr.isEmpty {
                    return FileManager.default.temporaryDirectory.appendingPathComponent(defaultFileName)
                }
                let url = URL(fileURLWithPath: (pathStr as NSString).expandingTildeInPath)
                guard !FileManager.default.fileExists(atPath: url.path) else {
                    throw CommandError("\(url.path) already exists")
                }
                return url
            }
            switch action {
            case "svg", "pdf", "gcode":
                return try await MainActor.run {
                    let id = try view.node(named: nodeArg)
                    guard let draft = view.panes[id] as? DraftNode else {
                        throw CommandError("target node is not a DraftNode")
                    }
                    switch action {
                    case "svg":
                        let url = try checkedExportURL(defaultFileName: "draft.svg")
                        try draft.exportSVG(to: url)
                        return .string(url.path)
                    case "pdf":
                        let url = try checkedExportURL(defaultFileName: "draft.pdf")
                        try draft.exportPDF(to: url)
                        return .string(url.path)
                    default:
                        let url = try checkedExportURL(defaultFileName: "draft.gcode")
                        try draft.exportGCode(to: url)
                        return .string(url.path)
                    }
                }
            case "stop":
                return await MainActor.run {
                    let wasRunning = view.activeDraftStreamTask != nil
                    let stoppedPort = view.activeDraftStreamPort
                    view.activeDraftStreamTask?.cancel()
                    view.activeDraftStreamTask = nil
                    view.activeDraftStreamPort = nil
                    if wasRunning {
                        view.patchbayState.logCommand("# draft stream stopped\(stoppedPort.map { " (\($0))" } ?? "")")
                    }
                    return .object([
                        "stopped": .bool(wasRunning),
                        "port": stoppedPort.map(JSONValue.string) ?? .null,
                    ])
                }
            case "stream":
                let confirmed: Bool = { if case .bool(let b)? = args["confirm"] { return b }; return false }()
                let baud: Int = {
                    if case .number(let n)? = args["baud"] {
                        return Int(clampingRounded: n, to: 50...4_000_000)
                    }
                    return 115_200
                }()
                let resolvedPort = URL(fileURLWithPath: portStr).standardizedFileURL.path
                let streamTask = try await MainActor.run { () -> Task<Int, Error> in
                    if let activePort = view.activeDraftStreamPort, view.activeDraftStreamTask != nil {
                        throw CommandError("a G-code stream is already running on '\(activePort)'; run 'draft \(nodeArg) stop' first")
                    }
                    if view.serialIO.connectedPorts.contains(resolvedPort) || view.serialIO.connectedPorts.contains(portStr) {
                        throw CommandError("serial port '\(resolvedPort)' is open in Krama's serial reader; run 'serial disconnect \(resolvedPort)' before streaming G-code")
                    }
                    let id = try view.node(named: nodeArg)
                    guard let draft = view.panes[id] as? DraftNode else {
                        throw CommandError("target node is not a DraftNode")
                    }
                    let gcode = draft.generateGCode()
                    let task = Task.detached(priority: .userInitiated) {
                        try DraftNode.streamGCodeLines(gcode, toSerialPort: resolvedPort, baud: baud, confirm: confirmed)
                    }
                    view.activeDraftStreamTask = task
                    view.activeDraftStreamPort = resolvedPort
                    return task
                }
                do {
                    let sent = try await streamTask.value
                    await MainActor.run {
                        if view.activeDraftStreamTask == streamTask {
                            view.activeDraftStreamTask = nil
                            view.activeDraftStreamPort = nil
                        }
                    }
                    return .object(["port": .string(resolvedPort), "baud": .number(Double(baud)), "lines": .number(Double(sent))])
                } catch {
                    await MainActor.run {
                        if view.activeDraftStreamTask == streamTask {
                            view.activeDraftStreamTask = nil
                            view.activeDraftStreamPort = nil
                        }
                    }
                    throw error
                }
            default:
                throw CommandError("unknown draft action '\(action)'. Use svg, pdf, gcode, stream, or stop")
            }
        }
        registry.register(CommandSpec("group", "Group nodes into a reusable GroupNode",
                                      params: [CommandParam("name", .string, "group name"),
                                               CommandParam("members", .string, "comma-separated node names")],
                                      effect: .editsGraph)) { [weak self] args in
            let gname = args["name"]?.stringValue ?? "group"
            let rawMembers = (args["members"]?.stringValue ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let ids = try rawMembers.map { try view.node(named: $0) }
            let created = try view.createGroupNode(name: gname, members: ids)
            self?.refreshStudio()
            return .string(created)
        }
        registry.register(CommandSpec("ungroup", "Remove a GroupNode wrapper",
                                      params: [CommandParam("name", .string, "group name")],
                                      effect: .editsGraph)) { [weak self] args in
            let msg = try view.ungroupNode(named: args["name"]?.stringValue ?? "")
            self?.refreshStudio()
            return .string(msg)
        }
        registry.register(CommandSpec("studio", "Phase 7/8 Studio workspaces: `save`, `load`, `new`, `templates`, `dump-toml`, or `export-script`",
                                       params: [CommandParam("action", .string, "save, load, new, templates, dump-toml, or export-script"),
                                                CommandParam("target", .string, required: false, "file path (for save/load) or template name (blank, shader-lab, live-vj, projection)"),
                                                CommandParam("out", .path, required: false, "optional output .studio.toml or script file path"),
                                                CommandParam("embed", .bool, required: false, "when saving, embed Board assets inline instead of linking paths"),
                                                CommandParam("force", .bool, required: false, "overwrite existing output file")],
                                       effect: .editsGraph)) { [weak self] args in
             let action = (args["action"]?.stringValue ?? "dump-toml").lowercased()
             let targetArg = args["target"]?.stringValue
             let outArg = args["out"]?.stringValue
             let force = args["force"] == .bool(true)
             switch action {
             case "save":
                 guard self?.registry.allowExternal == true else {
                     throw CommandError("studio save: external side-effect commands are disabled in Settings › Agents")
                 }
                 guard let path = outArg ?? targetArg, !path.isEmpty else {
                     throw CommandError("usage: krm studio save <file.studio.toml>")
                 }
                 let embedOverride: Bool? = args["embed"].map { $0 == .bool(true) }
                 return .string(try view.saveWorkspace(to: path, embedOverride: embedOverride, overwrite: force))
             case "load":
                 guard let path = outArg ?? targetArg, !path.isEmpty else {
                     throw CommandError("usage: krm studio load <file.studio.toml>")
                 }
                 let name = try view.loadWorkspace(from: path)
                 self?.refreshInspector(); self?.refreshStudio(); self?.refreshPatchbay(); self?.refreshDeck()
                 return .string(name)
             case "new":
                 if let outArg, !outArg.isEmpty, self?.registry.allowExternal != true {
                     throw CommandError("studio new: external side-effect commands are disabled in Settings › Agents")
                 }
                 let tmpl = (targetArg?.isEmpty == false ? targetArg! : "shader-lab")
                 let name = try view.newWorkspace(template: tmpl, outPath: outArg)
                 self?.refreshInspector(); self?.refreshStudio(); self?.refreshPatchbay(); self?.refreshDeck()
                 return .string(name)
             case "templates":
                 return .array(StudioWorkspace.TemplateKind.allCases.map {
                     .object(["name": .string($0.rawValue), "about": .string($0.summary)])
                 })
             case "export-script":
                 if let dest = outArg ?? targetArg, !dest.isEmpty, self?.registry.allowExternal != true {
                     throw CommandError("studio export-script: external side-effect commands are disabled in Settings › Agents")
                 }
                 return .string(try view.exportStudioScript(to: outArg ?? targetArg, overwrite: force))
            case "dump-toml":
                return .string(view.canonicalStudioTOML())
            default:
                throw CommandError("unknown studio action '\(action)'; use save, load, new, templates, export-script, or dump-toml")
            }
        }
        registry.register(CommandSpec("board", "Manage the Phase 8.3 Moodboard: list, open, float, dock, top, borderless, add-media, add-file, add-swatch, add-note, sample, select, group, ungroup, connect, disconnect, to-ramp, embed, arrange, move, rm, clear",
                                      params: [CommandParam("action", .string, required: false, "list (default), open, float, dock, top, borderless, add-media, add-file, add-swatch, add-note, sample, select, group, ungroup, connect, disconnect, to-ramp, embed, arrange, move, rm, or clear"),
                                               CommandParam("target", .string, required: false, "file path (image, clip, shader, md, pdf, txt), hex color, title/id, or group name"),
                                               CommandParam("value", .string, required: false, "note body, swatch title, target id (for connect), comma-separated members, or 'x,y'"),
                                               CommandParam("swatches", .bool, required: false, "when sampling colors, also add swatch cards (default true)")],
                                      effect: .editsGraph)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "list").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let value = args["value"]?.stringValue
            switch action {
            case "list", "":
                let items: [JSONValue] = view.moodboard.items.map { item in
                    var obj: [String: JSONValue] = [
                        "id": .string(item.id),
                        "kind": .string(item.kind.rawValue),
                        "title": .string(item.title),
                        "x": .number(item.x),
                        "y": .number(item.y),
                    ]
                    if let p = item.filePath { obj["file"] = .string(p) }
                    if let c = item.colorHex { obj["color"] = .string(c) }
                    if let n = item.noteText { obj["note"] = .string(n) }
                    if let g = item.groupName { obj["group"] = .string(g) }
                    if !item.palette.isEmpty { obj["palette"] = .array(item.palette.map(JSONValue.string)) }
                    return .object(obj)
                }
                let groups: [JSONValue] = view.moodboard.groups.map { g in
                    .object(["name": .string(g.name), "color": .string(g.colorHex), "x": .number(g.x), "y": .number(g.y)])
                }
                let connectors: [JSONValue] = view.moodboard.connectors.map { c in
                    var obj: [String: JSONValue] = [
                        "id": .string(c.id),
                        "from": .string(c.fromID),
                        "to": .string(c.toID),
                        "color": .string(c.colorHex),
                    ]
                    if let l = c.label { obj["label"] = .string(l) }
                    return .object(obj)
                }
                return .object(["items": .array(items), "groups": .array(groups), "connectors": .array(connectors)])
            case "open":
                self?.switchLens(.board)
                return .string("board")
            case "float", "popout":
                let want = target.lowercased()
                let open = (want == "off" || want == "false") ? false : (want == "on" || want == "true" ? true : !(self?.isFloatingBoardOpen ?? false))
                self?.setFloatingBoardOpen(open)
                return .object(["floating": .bool(self?.isFloatingBoardOpen ?? open), "always_on_top": .bool(view.config.boardAlwaysOnTop), "borderless": .bool(view.config.boardBorderless)])
            case "dock":
                self?.setFloatingBoardOpen(false)
                return .string("docked")
            case "top", "always-on-top":
                var cfg = view.config
                let val = target.lowercased()
                cfg.boardAlwaysOnTop = (val == "on" || val == "true") ? true : ((val == "off" || val == "false") ? false : !cfg.boardAlwaysOnTop)
                self?.applyNewConfig(cfg, saveToFile: true)
                return .bool(cfg.boardAlwaysOnTop)
            case "borderless":
                var cfg = view.config
                let val = target.lowercased()
                cfg.boardBorderless = (val == "on" || val == "true") ? true : ((val == "off" || val == "false") ? false : !cfg.boardBorderless)
                self?.applyNewConfig(cfg, saveToFile: true)
                return .bool(cfg.boardBorderless)
            case "add-media", "add-file":
                guard !target.isEmpty else { throw CommandError("usage: krm board add-file <file>") }
                let item = view.moodboard.addMedia(path: target)
                self?.refreshBoard()
                return .object(["id": .string(item.id), "kind": .string(item.kind.rawValue), "title": .string(item.title), "palette": .array(item.palette.map(JSONValue.string))])
            case "select":
                let q = target.trimmingCharacters(in: .whitespacesAndNewlines)
                if q.isEmpty || q.lowercased() == "none" {
                    self?.moodboardModel.selectedIDs.removeAll()
                } else if q.lowercased() == "all" {
                    self?.moodboardModel.selectedIDs = Set(view.moodboard.items.map(\.id))
                } else {
                    let queries = q.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                    self?.moodboardModel.selectedIDs = Set(queries.compactMap { view.moodboard.item(matching: $0)?.id })
                }
                let selected = Array(self?.moodboardModel.selectedIDs ?? []).sorted()
                return .array(selected.map(JSONValue.string))
            case "add-swatch":
                guard !target.isEmpty, let item = view.moodboard.addSwatch(hex: target, title: value) else {
                    throw CommandError("usage: krm board add-swatch '#FF6600' [title]")
                }
                self?.refreshBoard()
                return .object(["id": .string(item.id), "color": .string(item.colorHex ?? target), "title": .string(item.title)])
            case "add-note":
                let title = target.isEmpty ? "Note" : target
                let item = view.moodboard.addNote(title: title, text: value ?? "")
                self?.refreshBoard()
                return .object(["id": .string(item.id), "title": .string(item.title)])
            case "sample":
                guard !target.isEmpty else { throw CommandError("usage: krm board sample <id-or-title>") }
                let create = args["swatches"] != .bool(false)
                let colors = view.moodboard.sampleItemColors(matching: target, createSwatches: create)
                guard !colors.isEmpty else { throw CommandError("no sampleable colors on '\(target)'") }
                self?.refreshBoard()
                return .array(colors.map(JSONValue.string))
            case "group":
                guard !target.isEmpty, let value, !value.isEmpty else {
                    throw CommandError("usage: krm board group <name> <id1,id2,...>")
                }
                let members = value.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard let g = view.moodboard.groupItems(named: target, queries: members) else {
                    throw CommandError("no matching Moodboard items for group '\(target)'")
                }
                self?.refreshBoard()
                return .string(g.name)
            case "ungroup":
                guard !target.isEmpty, view.moodboard.ungroup(named: target) else {
                    throw CommandError("no Moodboard group named '\(target)'")
                }
                self?.refreshBoard()
                return .string("ungrouped \(target)")
            case "connect":
                guard !target.isEmpty, let value, !value.isEmpty,
                      let conn = view.moodboard.connect(from: target, to: value) else {
                    throw CommandError("usage: krm board connect <from> <to>")
                }
                self?.refreshBoard()
                return .object(["id": .string(conn.id), "from": .string(conn.fromID), "to": .string(conn.toID)])
            case "disconnect":
                guard !target.isEmpty, view.moodboard.disconnect(matching: target) else {
                    throw CommandError("no Moodboard connector matching '\(target)'")
                }
                self?.refreshBoard()
                return .string("disconnected \(target)")
            case "embed":
                let mode = target.lowercased()
                var cfg = view.config
                if mode == "off" || mode == "link" || mode == "false" {
                    cfg.boardAssetMode = "link"
                    _ = view.moodboard.stripEmbeddedAssets()
                } else {
                    cfg.boardAssetMode = "embed"
                    _ = view.moodboard.embedAssets()
                }
                self?.applyNewConfig(cfg, saveToFile: true)
                self?.refreshBoard()
                return .string(cfg.boardAssetMode)
            case "to-ramp":
                let queries = target.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                var palette: [String] = []
                for q in queries {
                    if let item = view.moodboard.item(matching: q) {
                        if !item.palette.isEmpty { palette.append(contentsOf: item.palette) }
                        else if let hex = item.colorHex { palette.append(hex) }
                    } else if KramaCore.RGBColor(hex: q) != nil {
                        palette.append(q)
                    }
                }
                guard let self else { throw CommandError("board unavailable") }
                let rampName = try self.sendPaletteToRamp(palette, targetRamp: value)
                return .string(rampName)
            case "arrange":
                view.moodboard.autoArrange()
                self?.refreshBoard()
                return .number(Double(view.moodboard.items.count))
            case "move":
                guard !target.isEmpty, let value else { throw CommandError("usage: krm board move <id-or-title> 'x,y'") }
                let nums = value.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }
                guard nums.count == 2, view.moodboard.move(matching: target, x: nums[0], y: nums[1]) else {
                    throw CommandError("usage: krm board move <id-or-title> 'x,y'")
                }
                self?.refreshBoard()
                return .string("moved \(target)")
            case "rm", "remove":
                guard !target.isEmpty, view.moodboard.remove(matching: target) else {
                    throw CommandError("no Moodboard item matching '\(target)'")
                }
                self?.refreshBoard()
                return .string("removed \(target)")
            case "clear":
                view.moodboard = MoodboardState()
                self?.refreshBoard()
                return .string("cleared moodboard")
            default:
                throw CommandError("unknown board action '\(action)'")
            }
        }
        registerVaultCommands(view)
        registerWebCommands(view)
    }

    private func registerWebCommands(_ view: CanvasView) {
        registry.register(CommandSpec("web", "Manage Phase 8b KramaWeb panes: open, nav, reload, back, forward, eval, emit, extract-shader, capture",
                                      params: [CommandParam("action", .string, required: false, "open (default), nav, reload, back, forward, eval, emit, extract-shader, or capture"),
                                               CommandParam("target", .string, required: false, "URL / file path (for open) or WebNode name"),
                                               CommandParam("value", .string, required: false, "URL (nav), JS snippet (eval), channel (emit), or 'snapshot'/'live' (capture)"),
                                               CommandParam("number", .number, required: false, "numeric value for emit")],
                                      effect: .editsGraph)) { [weak self] args in
            try MainActor.assumeIsolated {
                let action = (args["action"]?.stringValue ?? "open").lowercased()
                let target = args["target"]?.stringValue ?? ""
                let value = args["value"]?.stringValue

                let resolveWeb: (String) throws -> (id: NodeID, node: WebNode, name: String) = { q in
                    if !q.isEmpty, let id = try? view.node(named: q), let w = view.panes[id] as? WebNode {
                        return (id, w, view.nodeName(id) ?? q)
                    }
                    if let fid = view.focused, let w = view.panes[fid] as? WebNode {
                        return (fid, w, view.nodeName(fid) ?? w.name)
                    }
                    if let (id, w) = view.panes.compactMap({ k, v in (v as? WebNode).map { (k, $0) } }).first {
                        return (id, w, view.nodeName(id) ?? w.name)
                    }
                    throw CommandError("no WebNode open; create one with 'krm web open <url-or-file>'")
                }

                switch action {
                case "open", "":
                    guard self?.registry.allowExternal == true else {
                        throw CommandError("web open: external side-effect commands are disabled in Settings › Agents")
                    }
                    let url = target.isEmpty ? "krama://welcome" : target
                    let name = try view.openWeb(target: url)
                    self?.switchLens(.workbench)
                    self?.refreshStudio()
                    self?.refreshInspector()
                    return .string(name)
                case "nav", "navigate":
                    guard self?.registry.allowExternal == true else {
                        throw CommandError("web nav: external side-effect commands are disabled in Settings › Agents")
                    }
                    let web = try resolveWeb(target)
                    guard let nextURL = value ?? (target.contains("://") || target.contains(".") ? target : nil), !nextURL.isEmpty else {
                        throw CommandError("usage: krm web nav <node> <url>")
                    }
                    web.node.navigate(to: nextURL)
                    self?.refreshInspector()
                    return .string(web.node.urlString)
                case "reload":
                    let web = try resolveWeb(target)
                    web.node.reload()
                    return .string("reloaded \(web.name)")
                case "back":
                    let web = try resolveWeb(target)
                    web.node.goBack()
                    return .string("back \(web.name)")
                case "forward":
                    let web = try resolveWeb(target)
                    web.node.goForward()
                    return .string("forward \(web.name)")
                case "eval":
                    guard self?.registry.allowExternal == true else {
                        throw CommandError("web eval: external side-effect commands are disabled in Settings › Agents")
                    }
                    let web = try resolveWeb(target)
                    guard let js = value, !js.isEmpty else { throw CommandError("usage: krm web eval <node> <js>") }
                    web.node.paneView.evaluateJS(js)
                    return .string("evaluated on \(web.name)")
                case "emit":
                    let web = try resolveWeb(target)
                    let channel = value ?? "signal"
                    let num = args["number"]?.numberValue ?? 0.5
                    web.node.injectSignal(channel, value: num)
                    return .object(["node": .string(web.name), "channel": .string(channel), "value": .number(num)])
                case "capture":
                    let web = try resolveWeb(target)
                    if let mode = value, (mode == "snapshot" || mode == "live") {
                        web.node.captureMode = mode
                    }
                    web.node.setTextureCaptureEnabled(true)
                    return .object(["node": .string(web.name), "mode": .string(web.node.captureMode), "active": .bool(web.node.textureCaptureEnabled)])
                case "extract-shader", "shader":
                    guard self?.registry.allowExternal == true else {
                        throw CommandError("web extract-shader: external side-effect commands are disabled in Settings › Agents")
                    }
                    let web = try resolveWeb(target)
                    web.node.paneView.extractShaderSnippet { extracted in
                        Task { @MainActor in
                            if let extracted {
                                _ = try? view.openExtractedShader(title: extracted.title, code: extracted.code)
                            }
                        }
                    }
                    return .string("extracting shader from \(web.name)")
                default:
                    throw CommandError("unknown web action '\(action)'")
                }
            }
        }
    }

    // MARK: Phase 8.4 — Vault & Capture Region

    func wireVaultCallbacks(_ view: CanvasView) {
        vaultStore.load()
        // Sync persisted folders with config.toml if configured, or adopt persisted Vault folders asynchronously.
        let folders = !view.config.vaultFolders.isEmpty ? view.config.vaultFolders : vaultStore.manifest.folders
        refreshVault()
        if !folders.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.reindexVault()
            }
        }

        view.vaultReferenceDescriber = { [weak self] token in
            self?.vaultStore.describeReference(token)
        }

        vaultModel.onQueryChanged = { [weak self] in
            self?.refreshVault()
        }
        vaultModel.onAddFolder = { [weak self, weak view] in
            guard let self, let view else { return }
            let panel = NSOpenPanel()
            panel.title = "Add Folder to Krama Vault"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
            var cfg = view.config
            for url in panel.urls {
                let p = url.standardizedFileURL.path
                if !cfg.vaultFolders.contains(p) { cfg.vaultFolders.append(p) }
            }
            self.applyNewConfig(cfg, saveToFile: true)
            self.reindexVault()
        }
        vaultModel.onRemoveFolder = { [weak self, weak view] path in
            guard let self, let view else { return }
            var cfg = view.config
            cfg.vaultFolders.removeAll { $0 == path }
            self.applyNewConfig(cfg, saveToFile: true)
            self.reindexVault()
        }
        vaultModel.onReindex = { [weak self] in
            self?.reindexVault()
        }
        vaultModel.onCaptureRegion = { [weak self] in
            self?.captureRegionInteractive()
        }
        vaultModel.onOpenAsset = { [weak self, weak view] asset in
            guard let self, let view else { return }
            if asset.kind == .workspace {
                do {
                    _ = try view.loadWorkspace(from: asset.path)
                } catch {
                    self.showWorkspaceLoadError(error, path: asset.path, view: view)
                    return
                }
            } else {
                _ = try? view.preview(path: asset.path)
                self.switchLens(.workbench)
            }
            self.refreshInspector()
            self.refreshStudio()
            self.refreshPatchbay()
            self.refreshDeck()
        }
        vaultModel.onAddToBoard = { [weak self, weak view] asset in
            guard let view else { return }
            var item = view.moodboard.addMedia(path: asset.path)
            if !asset.palette.isEmpty { item.palette = asset.palette; item.colorHex = asset.palette.first }
            if let idx = view.moodboard.items.firstIndex(where: { $0.id == item.id }) {
                view.moodboard.items[idx] = item
            }
            self?.refreshBoard()
        }
        vaultModel.onUpdateMetadata = { [weak self] id, tags, bpm in
            guard let self else { return }
            _ = self.vaultStore.setTags(tags, matching: id)
            _ = self.vaultStore.setBPM(bpm, matching: id)
            try? self.vaultStore.save()
            self.refreshVault()
        }
    }

    func reindexVault() {
        guard let view else { return }
        let folders = view.config.vaultFolders
        let storeCopy = vaultStore
        vaultIndexGeneration &+= 1
        let gen = vaultIndexGeneration
        Task.detached(priority: .utility) {
            var updated = storeCopy
            _ = updated.reindex(folders: folders)
            _ = updated.detectDuplicates()
            await MainActor.run { [weak self] in
                guard let self, self.vaultIndexGeneration == gen else { return }
                var merged = updated
                merged.mergeLiveEdits(from: self.vaultStore)
                self.vaultStore = merged
                // Advance generation after committing the reindexed store so any concurrent
                // `vault duplicates` task that snapshotted pre-reindex state cannot overwrite it.
                self.vaultIndexGeneration &+= 1
                try? self.vaultStore.save()
                self.refreshVault()
                self.view?.emit("vault_indexed", [
                    "total": .number(Double(self.vaultStore.manifest.assets.count)),
                    "duplicates": .number(Double(self.vaultStore.duplicateAssetIDs().count)),
                ])
            }
        }
    }

    func refreshVault() {
        let query = VaultQuery(
            text: vaultModel.searchText,
            smartFolder: vaultModel.smartFolder,
            tags: vaultModel.selectedTag.map { [$0] } ?? [],
            colorHex: vaultModel.colorFilterHex
        )
        vaultModel.assets = vaultStore.search(query, limit: 300)
        vaultModel.allTags = vaultStore.allTags()
        vaultModel.folders = vaultStore.manifest.folders
        vaultModel.totalCount = vaultStore.manifest.assets.count
        vaultModel.duplicateCount = vaultStore.duplicateAssetIDs().count
        vaultModel.lastIndexMs = vaultStore.manifest.lastIndexMs
    }

    func captureRegionInteractive() {
        let fm = FileManager.default
        try? fm.createDirectory(at: vaultStore.capturesDirectory, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let dest = vaultStore.capturesDirectory.appendingPathComponent("capture-\(stamp).png").path
        Task.detached(priority: .userInitiated) {
            let ok = Self.runScreenCapture(bounds: nil, destPath: dest)
            await MainActor.run { [weak self] in
                guard let self, ok, FileManager.default.fileExists(atPath: dest) else { return }
                let asset = self.vaultStore.registerFile(at: dest, folder: self.vaultStore.capturesDirectory.path, tags: ["capture"])
                try? self.vaultStore.save()
                self.refreshVault()
                if let view = self.view, self.content?.showsBoard == true {
                    _ = view.moodboard.addMedia(path: asset.path)
                    self.refreshBoard()
                }
            }
        }
    }

    private nonisolated static func runScreenCapture(bounds: String?, destPath: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        if let bounds, !bounds.isEmpty {
            proc.arguments = ["-x", "-R", bounds, destPath]
        } else {
            proc.arguments = ["-x", "-i", destPath]
        }
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func registerVaultCommands(_ view: CanvasView) {
        registry.registerAsync(CommandSpec("vault", "Manage the Phase 8.4 Vault: status, index, folders, add-folder, rm-folder, search, tag, bpm, duplicates, open, board",
                                           params: [CommandParam("action", .string, required: false, "status (default), index, folders, add-folder, rm-folder, search, tag, bpm, duplicates, open, board"),
                                                    CommandParam("target", .string, required: false, "folder path, search query, or asset id/name"),
                                                    CommandParam("value", .string, required: false, "comma-separated tags or BPM value"),
                                                    CommandParam("kind", .string, required: false, "smart folder filter (all, shaders, media, audio, documents, luts, models, workspaces, captures, duplicates, recent)"),
                                                    CommandParam("color", .string, required: false, "hex color filter like '#FF5500'"),
                                                    CommandParam("tag", .string, required: false, "tag filter")],
                                           effect: .editsGraph)) { [weak self, weak view] args in
            guard let self, let view else { throw CommandError("vault unavailable") }
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let value = args["value"]?.stringValue

            // Hash files for duplicate detection off the main thread (matches `reindexVault()`).
            if action == "duplicates" {
                let (storeCopy, gen) = await MainActor.run { (self.vaultStore, self.vaultIndexGeneration) }
                let (updatedStore, groups): (VaultStore, [VaultDuplicateGroup]) = await Task.detached(priority: .utility) {
                    var s = storeCopy
                    let g = s.detectDuplicates()
                    return (s, g)
                }.value
                await MainActor.run {
                    guard self.vaultIndexGeneration == gen else { return }
                    var merged = updatedStore
                    merged.mergeLiveEdits(from: self.vaultStore)
                    self.vaultStore = merged
                    try? self.vaultStore.save()
                    self.refreshVault()
                }
                let encoded: [JSONValue] = groups.map { g in
                    .object([
                        "hash": .string(g.hash),
                        "size": .number(Double(g.fileSize)),
                        "files": .array(g.assets.map { .string($0.path) }),
                    ])
                }
                return .array(encoded)
            }

            return try await MainActor.run {
                switch action {
                case "status", "stats", "":
                    return .object([
                        "total": .number(Double(self.vaultStore.manifest.assets.count)),
                        "folders": .array(self.vaultStore.manifest.folders.map(JSONValue.string)),
                        "duplicates": .number(Double(self.vaultStore.duplicateAssetIDs().count)),
                        "last_index_ms": .number(self.vaultStore.manifest.lastIndexMs),
                        "index_path": .string(self.vaultStore.indexURL.path),
                    ])
                case "folders":
                    return .array(self.vaultStore.manifest.folders.map(JSONValue.string))
                case "add-folder":
                    guard !target.isEmpty else { throw CommandError("usage: krm vault add-folder <folder>") }
                    let expanded = URL(fileURLWithPath: (target as NSString).expandingTildeInPath).standardizedFileURL.path
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                        throw CommandError("not a folder: \(expanded)")
                    }
                    var cfg = view.config
                    if !cfg.vaultFolders.contains(expanded) { cfg.vaultFolders.append(expanded) }
                    self.applyNewConfig(cfg, saveToFile: true)
                    return .object(["indexing": .bool(true), "folders": .array(cfg.vaultFolders.map(JSONValue.string))])
                case "rm-folder":
                    guard !target.isEmpty else { throw CommandError("usage: krm vault rm-folder <folder>") }
                    let expanded = URL(fileURLWithPath: (target as NSString).expandingTildeInPath).standardizedFileURL.path
                    var cfg = view.config
                    cfg.vaultFolders.removeAll { $0 == expanded }
                    self.applyNewConfig(cfg, saveToFile: true)
                    return .object(["indexing": .bool(true), "folders": .array(cfg.vaultFolders.map(JSONValue.string))])
                case "index", "reindex":
                    self.reindexVault()
                    return .object([
                        "indexing": .bool(true),
                        "total": .number(Double(self.vaultStore.manifest.assets.count)),
                        "folders": .array(view.config.vaultFolders.map(JSONValue.string)),
                    ])
                case "search":
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let sf = args["kind"]?.stringValue.flatMap(VaultSmartFolder.init(rawValue:)) ?? .all
                    let tagFilter = args["tag"]?.stringValue.map { [$0] } ?? []
                    let colorFilter = args["color"]?.stringValue
                    let q = VaultQuery(text: target, smartFolder: sf, tags: tagFilter, colorHex: colorFilter)
                    let hits = self.vaultStore.search(q, limit: 100)
                    let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    let items: [JSONValue] = hits.map { a in
                        var obj: [String: JSONValue] = [
                            "id": .string(a.id),
                            "name": .string(a.fileName),
                            "kind": .string(a.kind.rawValue),
                            "path": .string(a.path),
                            "tags": .array(a.tags.map(JSONValue.string)),
                            "palette": .array(a.palette.map(JSONValue.string)),
                        ]
                        if let bpm = a.bpm { obj["bpm"] = .number(bpm) }
                        if let meta = a.smartMeta { obj["meta"] = .string(meta) }
                        return .object(obj)
                    }
                    return .object(["count": .number(Double(hits.count)), "elapsed_ms": .number(ms), "items": .array(items)])
                case "tag":
                    guard !target.isEmpty, let value else { throw CommandError("usage: krm vault tag <id-or-name> <tag1,tag2>") }
                    let tags = value.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                    guard let updated = self.vaultStore.setTags(tags, matching: target) else {
                        throw CommandError("no Vault asset matching '\(target)'")
                    }
                    try? self.vaultStore.save()
                    self.refreshVault()
                    return .object(["id": .string(updated.id), "name": .string(updated.fileName), "tags": .array(updated.tags.map(JSONValue.string))])
                case "bpm":
                    guard !target.isEmpty else { throw CommandError("usage: krm vault bpm <id-or-name> <bpm>") }
                    var bpm: Double?
                    if let value, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                        guard let parsed = Double(value), parsed.isFinite, (1.0...999.0).contains(parsed) else {
                            throw CommandError("BPM must be a number between 1 and 999 (got '\(value)')")
                        }
                        bpm = parsed
                    }
                    guard let updated = self.vaultStore.setBPM(bpm, matching: target) else {
                        throw CommandError("no Vault asset matching '\(target)'")
                    }
                    try? self.vaultStore.save()
                    self.refreshVault()
                    return .object(["id": .string(updated.id), "name": .string(updated.fileName), "bpm": updated.bpm.map(JSONValue.number) ?? .null])
                case "open":
                    guard !target.isEmpty, let asset = self.vaultStore.asset(matching: target) else {
                        throw CommandError("no Vault asset matching '\(target)'")
                    }
                    if asset.kind == .workspace {
                        _ = try view.loadWorkspace(from: asset.path)
                    } else {
                        _ = try view.preview(path: asset.path)
                        self.switchLens(.workbench)
                    }
                    self.refreshInspector()
                    self.refreshStudio()
                    self.refreshPatchbay()
                    return .string(asset.fileName)
                case "board":
                    guard !target.isEmpty, let asset = self.vaultStore.asset(matching: target) else {
                        throw CommandError("no Vault asset matching '\(target)'")
                    }
                    let item = view.moodboard.addMedia(path: asset.path)
                    self.refreshBoard()
                    return .object(["id": .string(item.id), "title": .string(item.title)])
                default:
                    throw CommandError("unknown vault action '\(action)'")
                }
            }
        }

        registry.register(CommandSpec("capture-region", "Capture a macOS screen region straight into the Vault (and optionally Moodboard)",
                                      params: [CommandParam("bounds", .string, required: false, "optional 'x,y,w,h' rectangle (omit for interactive crosshair)"),
                                               CommandParam("name", .string, required: false, "optional capture filename stem"),
                                               CommandParam("board", .bool, required: false, "also add capture to the Moodboard (default false)")],
                                      effect: .externalSideEffect)) { [weak self] args in
            guard let self else { throw CommandError("vault unavailable") }
            let bounds = args["bounds"]?.stringValue
            let rawStem = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let stem = rawStem.isEmpty ? "capture-\(Int(Date().timeIntervalSince1970))" : rawStem.replacingOccurrences(of: "/", with: "-")
            let fileName = stem.lowercased().hasSuffix(".png") ? stem : "\(stem).png"
            try? FileManager.default.createDirectory(at: self.vaultStore.capturesDirectory, withIntermediateDirectories: true)
            let dest = self.vaultStore.capturesDirectory.appendingPathComponent(fileName).path

            guard let bounds, !bounds.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.captureRegionInteractive()
                return .string("interactive region capture started")
            }
            guard Self.runScreenCapture(bounds: bounds, destPath: dest),
                  FileManager.default.fileExists(atPath: dest) else {
                throw CommandError("screen capture cancelled or failed")
            }
            let asset = self.vaultStore.registerFile(at: dest, folder: self.vaultStore.capturesDirectory.path, tags: ["capture"])
            try? self.vaultStore.save()
            self.refreshVault()
            if args["board"] == .bool(true) {
                _ = view.moodboard.addMedia(path: asset.path)
                self.refreshBoard()
            }
            return .object([
                "id": .string(asset.id),
                "path": .string(asset.path),
                "palette": .array(asset.palette.map(JSONValue.string)),
            ])
        }

        registry.register(CommandSpec("window", "Control window float & asset storage mode: status, top (on/off/toggle), borderless (on/off/toggle), embed (on/off)",
                                      params: [CommandParam("action", .string, required: false, "status (default), top, borderless, or embed"),
                                               CommandParam("value", .string, required: false, "on, off, or toggle")],
                                      effect: .editsGraph)) { [weak self] args in
            guard let self else { throw CommandError("window unavailable") }
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            let val = (args["value"]?.stringValue ?? "toggle").lowercased()
            var cfg = view.config
            switch action {
            case "status", "":
                return .object([
                    "always_on_top": .bool(cfg.windowAlwaysOnTop),
                    "borderless": .bool(cfg.windowBorderless),
                    "board_asset_mode": .string(cfg.boardAssetMode),
                ])
            case "top", "float", "always-on-top":
                cfg.windowAlwaysOnTop = (val == "on" || val == "true") ? true : ((val == "off" || val == "false") ? false : !cfg.windowAlwaysOnTop)
            case "borderless":
                cfg.windowBorderless = (val == "on" || val == "true") ? true : ((val == "off" || val == "false") ? false : !cfg.windowBorderless)
            case "embed":
                cfg.boardAssetMode = (val == "off" || val == "false" || val == "link") ? "link" : "embed"
            default:
                throw CommandError("unknown window action '\(action)'")
            }
            self.applyNewConfig(cfg, saveToFile: true)
            return .object([
                "always_on_top": .bool(cfg.windowAlwaysOnTop),
                "borderless": .bool(cfg.windowBorderless),
                "board_asset_mode": .string(cfg.boardAssetMode),
            ])
        }
    }
}
