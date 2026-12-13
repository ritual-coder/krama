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
    // MARK: Show Deck (KRAMA_SPEC.md Phase 6.2)


    func syncWorkbenchEditorVisibility() {
        let frames = bodyFrames()
        let hiddenLens = (patchbayState.activeLens == .patchbay || patchbayState.activeLens == .board || patchbayState.activeLens == .stage3d)
        for (id, editor) in editors {
            editor.view.isHidden = hiddenLens || frames[id] == nil
        }
        for (id, node) in panes {
            guard let web = node as? WebNode else { continue }
            let hidden = hiddenLens || frames[id] == nil
            web.paneView.isHidden = hidden
            web.setSuspended(minimized.contains(id))
        }
    }

    func setEditorsHidden(_ hidden: Bool) {
        for editor in editors.values {
            editor.view.isHidden = hidden
        }
        needsPresent = true
    }

    func emitShowModeEvent(_ active: Bool) {
        emit("show_mode", ["active": .bool(active), "kiosk": .bool(showModeState.isKiosk)])
    }

    /// Re-verifies/opens fullscreen OutputNode for unattended Kiosk Watchdog recovery.
    func recoverKioskOutput(displayIndex: Int?) {
        let hasValidOutput = panes.values.contains { node in
            guard let out = node as? OutputNode else { return false }
            return out.paramValue("enabled") == .bool(true)
        }
        if !hasValidOutput {
            let wasLocked = showModeState.isActive
            showModeState.isActive = false
            defer { showModeState.isActive = wasLocked }
            if let source = paneRows().first(where: { $0.kind != "terminal" && $0.kind != "code" && $0.kind != "output" }) {
                _ = try? sendToOutput(named: source.name)
            } else {
                let target = displayIndex.map { "\($0)" } ?? (NSScreen.screens.count > 1 ? "1" : "0")
                _ = try? openOutput(target: target)
            }
        }
        for (id, node) in panes where node is OutputNode {
            guard let name = nodeName(id) else { continue }
            _ = try? edit(name, "enabled", "true")
            _ = try? edit(name, "fullscreen", "true")
            if let d = displayIndex {
                _ = try? edit(name, "display", "\(d)")
            }
        }
        needsPresent = true
    }

    /// Re-triggers rendering if the kiosk display link paused/stalled.
    func recoverKioskRenderStall() {
        applyTargetFPS()
        needsPresent = true
    }

    var hasActiveDeckActivity: Bool {
        showDeck.layers.contains { $0.activeColumn != nil || $0.previewColumn != nil || $0.queued != nil } || showDeck.crossfader > 0.001
    }

    func deckCurrentBeat() -> Double {
        masterClock.beatsTotal
    }

    func deckSlotKey(_ layer: Int, _ column: Int) -> String { "\(layer):\(column)" }

    func deckAssignFile(layer: Int, column: Int, path: String) throws {
        guard showDeck.layers.indices.contains(layer), (0..<showDeck.columns).contains(column) else {
            throw CommandError("deck slot L\(layer + 1):C\(column + 1) out of range")
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw CommandError("cannot read \(url.path)")
        }
        let key = deckSlotKey(layer, column)
        let clip = try ClipNode(id: NodeID(), url: url, context: context, muted: config.mutePreviewsByDefault)
        deckClips[key]?.stop()
        clip.setPixelSize(width: 960, height: 540)
        clip.onEnded = { [weak self] in
            guard let self else { return }
            let launched = self.showDeck.clipEnded(layer: layer, currentBeat: self.deckCurrentBeat())
            for ev in launched { self.retriggerDeckSlot(layer: ev.layer, column: ev.column) }
            self.needsPresent = true
            self.onDeckChanged?()
        }
        let defaultQuant = LaunchQuantization(rawValue: config.deckDefaultQuantize) ?? showDeck.defaultQuantize
        let defaultAuto = ClipAutopilot(rawValue: config.deckDefaultAutopilot) ?? .off
        if !config.videoLoopByDefault {
            clip.setParam("loop", .bool(false))
        }
        deckClips[key] = clip
        let slot = ShowDeckState.Clip(
            title: url.lastPathComponent,
            sourcePath: url.path,
            kind: clip.sourceKind,
            quantize: defaultQuant,
            autopilot: defaultAuto,
            beatSync: config.deckDefaultBeatSync,
            targetBeats: 8.0,
            loop: config.videoLoopByDefault
        )
        showDeck.setClip(slot, layer: layer, column: column)
        needsPresent = true
        onDeckChanged?()
    }

    func deckAssignPane(layer: Int, column: Int, nodeName: String) throws {
        guard showDeck.layers.indices.contains(layer), (0..<showDeck.columns).contains(column) else {
            throw CommandError("deck slot L\(layer + 1):C\(column + 1) out of range")
        }
        let id = try node(named: nodeName)
        guard let record = graph.snapshot.nodes[id] else { throw CommandError("no node named '\(nodeName)'") }
        let key = deckSlotKey(layer, column)
        deckClips[key]?.stop()
        deckClips[key] = nil
        let defaultQuant = LaunchQuantization(rawValue: config.deckDefaultQuantize) ?? showDeck.defaultQuantize
        let defaultAuto = ClipAutopilot(rawValue: config.deckDefaultAutopilot) ?? .off
        let slot = ShowDeckState.Clip(
            title: record.name,
            nodeName: record.name,
            kind: record.kind,
            quantize: defaultQuant,
            autopilot: defaultAuto,
            beatSync: config.deckDefaultBeatSync,
            targetBeats: 8.0,
            loop: config.videoLoopByDefault
        )
        showDeck.setClip(slot, layer: layer, column: column)
        needsPresent = true
        onDeckChanged?()
    }

    func deckUpdateClip(layer: Int, column: Int, clip: ShowDeckState.Clip?) {
        let key = deckSlotKey(layer, column)
        if clip == nil {
            deckClips[key]?.stop()
            deckClips[key] = nil
        } else if let clip, let node = deckClips[key] {
            node.setParam("quantize", .string(clip.quantize.label))
            node.setParam("autopilot", .string(clip.autopilot.label))
            node.setParam("beat_sync", .bool(clip.beatSync))
            node.setParam("beats", .float(clip.targetBeats))
            node.setParam("loop", .bool(clip.loop))
        }
        showDeck.setClip(clip, layer: layer, column: column)
        needsPresent = true
        onDeckChanged?()
    }

    func retriggerDeckSlot(layer: Int, column: Int) {
        let beat = deckCurrentBeat()
        let key = deckSlotKey(layer, column)
        if let node = deckClips[key] {
            node.retrigger(currentBeat: beat)
        } else if let slot = showDeck.clip(layer: layer, column: column),
                  let name = slot.nodeName,
                  let id = try? node(named: name) {
            (panes[id] as? ClipNode)?.retrigger(currentBeat: beat)
            (panes[id] as? VideoNode)?.seekToStart(play: true)
        }
    }

    func deckLaunch(layer: Int, column: Int, immediate: Bool = false) throws {
        guard showDeck.layers.indices.contains(layer), (0..<showDeck.columns).contains(column) else {
            throw CommandError("deck slot L\(layer + 1):C\(column + 1) out of range")
        }
        let fired = showDeck.launch(layer: layer, column: column, currentBeat: deckCurrentBeat(), forceImmediate: immediate)
        for ev in fired { retriggerDeckSlot(layer: ev.layer, column: ev.column) }
        needsPresent = true
        onDeckChanged?()
    }

    func deckLaunchColumn(_ column: Int, immediate: Bool = false) throws {
        guard (0..<showDeck.columns).contains(column) else {
            throw CommandError("deck column \(column + 1) out of range")
        }
        let fired = showDeck.launchColumn(column, currentBeat: deckCurrentBeat(), forceImmediate: immediate)
        for ev in fired { retriggerDeckSlot(layer: ev.layer, column: ev.column) }
        needsPresent = true
        onDeckChanged?()
    }

    func deckClearLayer(_ layer: Int) {
        showDeck.clearLayer(layer)
        needsPresent = true
        onDeckChanged?()
    }

    func deckTakePreview() {
        let fired = showDeck.takePreviewToProgram()
        for ev in fired { retriggerDeckSlot(layer: ev.layer, column: ev.column) }
        needsPresent = true
        onDeckChanged?()
    }

    func deckSendProgramToOutput() throws {
        if deckProgramOnOutput, let out = panes.first(where: { $0.value is OutputNode })?.key,
           let outName = graph.snapshot.nodes[out]?.name {
            selectPane(named: outName)
            return
        }
        if panes.values.contains(where: { $0 is OutputNode }) == false {
            _ = try openOutput()
        }
        deckProgramOnOutput = true
        needsPresent = true
        onDeckChanged?()
    }

    func deckThumbnails() -> (program: NSImage?, preview: NSImage?) {
        let pgm = deckProgramMix?.outputTexture.flatMap { textureThumbnail($0, maxWidth: 200) }
        let prv = deckPreviewMix?.outputTexture.flatMap { textureThumbnail($0, maxWidth: 200) }
        return (pgm, prv)
    }

    func stepShowDeck(_ commandBuffer: MTLCommandBuffer) {
        let beat = deckCurrentBeat()
        for case let clip as ClipNode in panes.values {
            clip.syncTempo(bpm: bpm, currentBeat: beat)
        }
        guard hasActiveDeckActivity || deckProgramOnOutput else { return }

        let fired = showDeck.advanceClock(currentBeat: beat)
        if !fired.isEmpty {
            for ev in fired { retriggerDeckSlot(layer: ev.layer, column: ev.column) }
            DispatchQueue.main.async { [weak self] in self?.onDeckChanged?() }
        }

        // Render active and preview deck-owned clips once per frame.
        var renderedKeys: Set<String> = []
        for l in showDeck.layers.indices {
            for col in [showDeck.layers[l].activeColumn, showDeck.layers[l].previewColumn].compactMap({ $0 }) {
                let key = deckSlotKey(l, col)
                guard renderedKeys.insert(key).inserted, let clip = deckClips[key] else { continue }
                clip.syncTempo(bpm: bpm, currentBeat: beat)
                clip.render(commandBuffer)
            }
        }

        func resolveLayers(preview: Bool) -> [(texture: MTLTexture, blend: KramaCore.BlendMode, opacity: Float)] {
            let anySolo = showDeck.layers.contains { $0.solo }
            var out: [(texture: MTLTexture, blend: KramaCore.BlendMode, opacity: Float)] = []
            for i in showDeck.layers.indices {
                let layer = showDeck.layers[i]
                if layer.bypass { continue }
                if anySolo && !layer.solo { continue }
                guard layer.opacity > 0.0001,
                      let col = showDeck.effectiveColumn(layer: i, preview: preview),
                      let slot = showDeck.clip(layer: i, column: col)
                else { continue }
                let tex: MTLTexture?
                if let owned = deckClips[deckSlotKey(i, col)] {
                    tex = owned.outputTexture
                } else if let name = slot.nodeName, let nid = try? node(named: name) {
                    tex = adjustedPicture(nid, commandBuffer) ?? panes[nid]?.outputTexture
                } else {
                    tex = nil
                }
                if let tex {
                    out.append((tex, layer.blendMode, Float(layer.opacity)))
                }
            }
            return out
        }

        if deckProgramMix == nil {
            deckProgramMix = try? MixNode(id: NodeID(), context: context, layerCount: max(4, showDeck.layers.count), width: 960, height: 540)
        }
        if deckPreviewMix == nil {
            deckPreviewMix = try? MixNode(id: NodeID(), context: context, layerCount: max(4, showDeck.layers.count), width: 960, height: 540)
        }

        let previewLayers = resolveLayers(preview: true)
        deckPreviewMix?.renderComposite(layers: previewLayers, commandBuffer: commandBuffer)
        let pgmLayers = resolveLayers(preview: false)
        deckProgramMix?.crossfaderCurve = config.mixCrossfaderCurve
        deckProgramMix?.renderComposite(
            layers: pgmLayers,
            preview: deckPreviewMix?.outputTexture,
            crossfade: Float(showDeck.crossfader),
            commandBuffer: commandBuffer
        )

        if deckProgramOnOutput, let tex = deckProgramMix?.outputTexture {
            for case let out as OutputNode in panes.values {
                out.setInputs(["in": tex])
                out.render(commandBuffer)
            }
        }
    }

    /// `krm cue node`: open a live `CueNode` stack pane on the canvas.
    func openCueNode(targetName: String? = nil) throws -> String {
        let trimmed = targetName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (trimmed?.isEmpty == false) ? trimmed! : "cue"
        let record = NodeRecord(name: graph.snapshot.uniqueName(label), kind: "cue", outputs: [Port("out", .texture)])
        let id = try graph.add(record)
        let cue = CueNode(id: id, context: context)
        cue.onSelectCue = { [weak self] number, fade in
            _ = try? self?.cueGo(query: "\(number)", fade: fade)
        }
        cue.updateDisplay(stack: cueStack)
        do {
            try placeVisualNode(cue, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    /// `krm timeline node`: open a live `TimelineNode` visual overview pane on the canvas.
    func openTimelineNode(targetName: String? = nil) throws -> String {
        let trimmed = targetName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (trimmed?.isEmpty == false) ? trimmed! : "timeline"
        let record = NodeRecord(name: graph.snapshot.uniqueName(label), kind: "timeline", outputs: [Port("out", .texture)])
        let id = try graph.add(record)
        let tlNode = TimelineNode(id: id, context: context)
        tlNode.onSetPlaying = { [weak self] on in
            guard let self else { return }
            self.timeline.isPlaying = on
            if on { self.lastTimelineTick = CACurrentMediaTime() }
            self.syncTimelineNodes()
            self.onDeckChanged?()
        }
        tlNode.onSetLoop = { [weak self] on in
            guard let self else { return }
            self.timeline.loop = on
            self.syncTimelineNodes()
            self.onDeckChanged?()
        }
        tlNode.onSeek = { [weak self] sec in
            guard let self else { return }
            self.timeline.seek(to: sec)
            let eval = self.timeline.evaluateCurrentTracks()
            self.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
            self.syncTimelineNodes()
            self.needsPresent = true
            self.onDeckChanged?()
        }
        tlNode.onSetDuration = { [weak self] dur in
            guard let self else { return }
            self.timeline.duration = max(1, dur)
            self.timeline.playhead = min(self.timeline.playhead, self.timeline.duration)
            self.syncTimelineNodes()
            self.onDeckChanged?()
        }
        tlNode.onSetSpeed = { [weak self] spd in
            guard let self else { return }
            self.timeline.speed = min(max(spd, 0.05), 8.0)
            self.syncTimelineNodes()
            self.onDeckChanged?()
        }
        tlNode.onReleaseWait = { [weak self] in
            guard let self else { return }
            if let fired = self.timeline.releaseWait() {
                self.emit("timeline_trigger", ["name": .string(fired.name), "address": .string(fired.condition.address), "manual": .bool(true)])
            }
            self.syncTimelineNodes()
            self.onDeckChanged?()
        }
        tlNode.onSetRecording = { [weak self] rec in
            self?.setTimelineRecording(rec)
        }
        tlNode.updateDisplay(state: timeline)
        do {
            try placeVisualNode(tlNode, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    func syncTimelineNodes() {
        for case let node as TimelineNode in panes.values {
            node.updateDisplay(state: timeline)
        }
    }

    func readTimelineTargetValue(for address: String) -> Double? {
        if let macro = Bus.macroName(address) {
            return macros[macro]
        }
        if let (name, setting) = Bus.nodeParts(address),
           let id = graph.snapshot.node(named: name)?.id,
           let resolved = resolveParam(id, setting) {
            if resolved.channel != nil {
                return normalizedSetting(id, setting)
            }
            switch paramValue(id, resolved.spec.name) {
            case .float(let f)?: return f
            case .int(let i)?: return Double(i)
            case .bool(let b)?: return b ? 1.0 : 0.0
            case .string(let s)?:
                if case .choice(let options) = resolved.spec.kind,
                   let idx = options.firstIndex(of: s) {
                    return Double(idx)
                }
                return nil
            default: return nil
            }
        }
        return busValue(address)
    }

    /// Adds, updates, or toggles a Timeline keyframe at the current playhead for `paramName` of `nodeName`.
    /// Auto-creates the track if it doesn't exist yet.
    func toggleTimelineKeyframe(nodeName: String, paramName: String) {
        guard let id = graph.snapshot.node(named: nodeName)?.id,
              let resolved = resolveParam(id, paramName) else { return }
        let address = Bus.nodeAddress(nodeName, paramName)
        let currentVal = readTimelineTargetValue(for: address) ?? 0.0
        let spec = resolved.spec
        let (lo, hi): (Double, Double) = {
            if resolved.channel != nil { return (0.0, 1.0) }
            switch spec.kind {
            case .number(let r):
                return (min(r.lowerBound, currentVal), max(r.upperBound, currentVal))
            case .bool:
                return (0.0, 1.0)
            case .choice(let options):
                return (0.0, Double(max(1, options.count - 1)))
            default:
                return (min(0.0, currentVal), max(1.0, currentVal))
            }
        }()

        let trackIndex: Int
        if let existing = timeline.tracks.firstIndex(where: { $0.address == address }) {
            trackIndex = existing
            if currentVal < timeline.tracks[trackIndex].minValue {
                timeline.tracks[trackIndex].minValue = currentVal
            }
            if currentVal > timeline.tracks[trackIndex].maxValue {
                timeline.tracks[trackIndex].maxValue = currentVal
            }
        } else {
            _ = timeline.addTrack(
                name: "\(nodeName).\(paramName)",
                address: address,
                minValue: lo,
                maxValue: hi
            )
            trackIndex = timeline.tracks.count - 1
        }

        let t = timeline.playhead
        if let nearIdx = timeline.tracks[trackIndex].keyframes.firstIndex(where: { abs($0.time - t) <= 0.03 }) {
            let existing = timeline.tracks[trackIndex].keyframes[nearIdx]
            if abs(existing.value - currentVal) <= 1e-4 {
                // Clicking again at the exact same time & value removes the keyframe
                timeline.tracks[trackIndex].keyframes.remove(at: nearIdx)
            } else {
                // Slider moved at this playhead -> update keyframe to the new value
                timeline.tracks[trackIndex].keyframes[nearIdx].value = currentVal
            }
        } else {
            timeline.tracks[trackIndex].upsertKeyframe(
                TimelineKeyframe(time: t, value: currentVal, interpolation: .bezier)
            )
        }
        timelineManualOverrides.remove(address)
        let eval = timeline.evaluateCurrentTracks()
        lastTimelineTrackValues = eval.busUpdates
        lastTimelineNamedValues = eval.trackValues
        syncTimelineNodes()
        needsPresent = true
    }

    /// Starts or stops live performance gesture recording on the Timeline (Phase 11.6).
    @discardableResult
    func setTimelineRecording(_ active: Bool, simplify: Bool = true) -> Int {
        if active {
            timelineManualOverrides.removeAll()
            timeline.startRecording(startPlayback: true)
            lastTimelineTick = CACurrentMediaTime()
            syncTimelineNodes()
            needsPresent = true
            emit("timeline_record", ["recording": .bool(true), "mode": .string(timeline.recordMode.rawValue)])
            onDeckChanged?()
            return 0
        } else {
            let simplifiedCount = timeline.stopRecording(simplify: simplify)
            timelineManualOverrides.removeAll()
            let eval = timeline.evaluateCurrentTracks()
            applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
            syncTimelineNodes()
            needsPresent = true
            emit("timeline_record", [
                "recording": .bool(false),
                "tracks_recorded": .number(Double(simplifiedCount)),
                "samples": .number(Double(timeline.activeTakeSampleCount)),
            ])
            onDeckChanged?()
            return simplifiedCount
        }
    }

    @discardableResult
    func undoTimelineRecordingTake() -> Bool {
        guard timeline.undoLastRecordingTake() else { return false }
        timelineManualOverrides.removeAll()
        let eval = timeline.evaluateCurrentTracks()
        applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
        syncTimelineNodes()
        needsPresent = true
        onDeckChanged?()
        return true
    }

    func simplifyTimelineTracks(trackID: UUID? = nil, epsilon: Double = 0.008) {
        for idx in timeline.tracks.indices {
            if let trackID, timeline.tracks[idx].id != trackID { continue }
            timeline.tracks[idx].simplifyAndFitBezier(epsilonNormalized: epsilon)
        }
        syncTimelineNodes()
        needsPresent = true
        onDeckChanged?()
    }

    /// Captures a live parameter adjustment (from Inspector, Control Surface, or MIDI/OSC/Gamepad patch)
    /// into the Timeline while `timeline.isRecording` is active.
    func recordLiveParameterGesture(nodeID: NodeID, param: String, value: ParamValue) {
        guard timeline.isRecording,
              let nodeName = graph.snapshot.nodes[nodeID]?.name,
              let resolved = resolveParam(nodeID, param) else { return }
        let spec = resolved.spec

        if spec.kind == .color, resolved.channel == nil, case .string(let hex) = value, let rgb = KramaCore.RGBColor(hex: hex) {
            let channels: [(String, Double)] = [("r", rgb.r), ("g", rgb.g), ("b", rgb.b), ("a", rgb.a)]
            for (ch, v) in channels {
                let addr = Bus.nodeAddress(nodeName, "\(spec.name).\(ch)")
                if timeline.recordSample(address: addr, name: "\(nodeName).\(spec.name).\(ch)", value: v, minValue: 0, maxValue: 1) {
                    timelineManualOverrides.insert(addr)
                }
            }
            return
        }

        let numeric: Double?
        let (lo, hi): (Double, Double)
        switch spec.kind {
        case .number(let range):
            if case .float(let f) = value { numeric = f }
            else if case .int(let i) = value { numeric = Double(i) }
            else { numeric = nil }
            lo = range.lowerBound
            hi = range.upperBound
        case .bool:
            if case .bool(let b) = value { numeric = b ? 1.0 : 0.0 } else { numeric = nil }
            lo = 0.0; hi = 1.0
        case .choice(let options):
            if case .string(let s) = value, let idx = options.firstIndex(of: s) { numeric = Double(idx) } else { numeric = nil }
            lo = 0.0; hi = Double(max(1, options.count - 1))
        case .color:
            if let ch = resolved.channel {
                numeric = normalizedColor(value, channel: ch)
            } else {
                numeric = nil
            }
            lo = 0.0; hi = 1.0
        case .text:
            return
        }
        guard let num = numeric, num.isFinite else { return }
        let addr = Bus.nodeAddress(nodeName, param)
        if timeline.recordSample(address: addr, name: "\(nodeName).\(param)", value: num, minValue: lo, maxValue: hi) {
            timelineManualOverrides.insert(addr)
        }
    }

    func applyTimelineUpdates(_ busUpdates: [String: Double], trackValues: [String: Double]) {
        lastTimelineTrackValues = busUpdates
        lastTimelineNamedValues = trackValues
        for (address, rawVal) in busUpdates where rawVal.isFinite {
            if timelineManualOverrides.contains(address) { continue }
            if let macro = Bus.macroName(address) {
                macros[macro] = rawVal
                continue
            }
            if address.hasPrefix("/osc/") {
                let v = Float(rawVal)
                if oscSent[address] != v {
                    oscSent[address] = v
                    osc?.send(String(address.dropFirst("/osc".count)), v)
                }
                continue
            }
            guard let (name, setting) = Bus.nodeParts(address),
                  let id = graph.snapshot.node(named: name)?.id,
                  let resolved = resolveParam(id, setting) else { continue }
            let spec = resolved.spec
            let val: ParamValue
            if let ch = resolved.channel {
                val = updatedColorValue(id: id, baseName: spec.name, channel: ch, unitValue: rawVal, range: nil)
            } else {
                switch spec.kind {
                case .number(let range):
                    let clamped = spec.unbounded ? rawVal : rawVal.clampedFinite(to: range)
                    val = .float(spec.snapped(clamped))
                case .bool:
                    val = .bool(rawVal >= 0.5)
                case .choice(let options) where !options.isEmpty:
                    let idx = Int(clampingRounded: rawVal, to: 0...(options.count - 1))
                    val = .string(options[idx])
                case .color:
                    val = updatedColorValue(id: id, baseName: spec.name, channel: nil, unitValue: rawVal, range: nil)
                default:
                    continue
                }
            }
            let isSignalKind = SignalNodeEngine.signalNodeKinds.contains(graph.snapshot.nodes[id]?.kind ?? "")
            if isSignalKind || (ParamSpec.drawingDefaults[spec.name] != nil && !isNodeOwnedParam(id, spec.name)) {
                if paramValue(id, spec.name) != val {
                    try? graph.setParam(id, spec.name, val)
                    needsPresent = true
                }
            } else if panes[id]?.paramValue(spec.name) != val {
                panes[id]?.setParam(spec.name, val)
                try? graph.setParam(id, spec.name, val)
                needsPresent = true
            }
        }
    }

    func stepTimeline(deterministicDelta: Double? = nil) {
        guard timeline.isPlaying || !timeline.tracks.isEmpty || !timeline.triggers.isEmpty else {
            lastTimelineTick = nil
            return
        }
        let now = CACurrentMediaTime()
        let dt: Double
        if let deterministicDelta {
            dt = deterministicDelta
        } else if timeline.isPlaying {
            dt = lastTimelineTick.map { max(0, now - $0) } ?? 0
            lastTimelineTick = now
        } else {
            lastTimelineTick = nil
            dt = 0
        }
        guard timeline.isPlaying else { return }
        let res = timeline.step(dt: dt, busValue: busValue)
        applyTimelineUpdates(res.busUpdates, trackValues: res.trackValues)
        for trig in res.firedTriggers {
            emit("timeline_trigger", [
                "name": .string(trig.name),
                "address": .string(trig.condition.address),
                "time": .number(trig.time),
            ])
        }
        if res.recordingFinished {
            timelineManualOverrides.removeAll()
            emit("timeline_record", [
                "recording": .bool(false),
                "tracks_recorded": .number(Double(timeline.activeTakeTrackIDs.count)),
                "samples": .number(Double(timeline.activeTakeSampleCount)),
            ])
        }
        syncTimelineNodes()
        if !res.firedTriggers.isEmpty || res.waitStateChanged || res.recordingFinished || (renderedFrameCount % 4 == 0) {
            DispatchQueue.main.async { [weak self] in self?.onDeckChanged?() }
        }
        needsPresent = true
    }
    func openSurface(targetName: String? = nil, aspect: String? = nil) throws -> String {
        if showModeState.isActive {
            throw CommandError("cannot open new panes while Show Mode is active")
        }
        let trimmed = targetName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedAspect = aspect.flatMap { AspectTarget.from(label: $0) }
        let label = (trimmed?.isEmpty == false && parsedAspect == nil) ? trimmed! : "surface"
        let defaultAspect = AspectTarget.from(label: config.surfaceDefaultAspect) ?? .native
        let chosenAspect = parsedAspect ?? aspect.flatMap { _ in AspectTarget.from(label: trimmed ?? "") } ?? defaultAspect
        var record = NodeRecord(name: graph.snapshot.uniqueName(label), kind: "surface", outputs: [Port("out", .texture)])
        let surface = try SurfaceNode(id: record.id, context: context, aspect: chosenAspect)
        surface.meshSubdivisions = config.surfaceMeshSubdivisions
        surface.snapHandles = config.surfaceSnapHandles
        var st = surface.state
        st.showCalibrationGrid = config.surfaceCalibrationGrid
        st.edgeBlend.gamma = config.surfaceEdgeBlendGamma
        for i in st.slices.indices {
            st.slices[i].resizeMesh(cols: config.surfaceMeshResolution, rows: config.surfaceMeshResolution)
        }
        surface.state = st
        record.inputs = surface.expectedInputPorts
        let id = try graph.add(record)
        do {
            try placeVisualNode(surface, record: record, id: id, autoPublish: false)
            focused = id
            needsPresent = true
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    func surfaceNode(named name: String, slice sliceNum: Double? = nil) throws -> (node: SurfaceNode, name: String) {
        let id = try node(named: name)
        guard let surf = panes[id] as? SurfaceNode else {
            throw CommandError("\(nodeName(id) ?? name) is not a surface node")
        }
        if let sliceNum {
            surf.setParam("active_slice", .float(sliceNum))
        }
        return (surf, nodeName(id) ?? name)
    }

    // MARK: Cue Stack & Crossfades (KRAMA_SPEC.md Phase 6.3)


    var hasActiveCueActivity: Bool {
        if cueStack.activeTransition != nil { return true }
        if let cur = cueStack.currentIndex, cueStack.cues.indices.contains(cur) {
            let c = cueStack.cues[cur]
            if c.autoFollowSeconds != nil || c.followTrigger != nil { return true }
        }
        return false
    }

    func syncCueNodes() {
        for case let cueNode as CueNode in panes.values {
            cueNode.updateDisplay(stack: cueStack)
        }
    }

    func currentCueValues() -> [String: ParamValue] {
        var values: [String: ParamValue] = [:]
        for id in allPanes {
            guard panes[id] is TerminalNode == false, panes[id] is CueNode == false, editors[id] == nil,
                  let name = graph.snapshot.nodes[id]?.name
            else { continue }
            for spec in paramSpecs(id) where spec.name != "publish_syphon" && spec.name != "blackout" && spec.name != "enabled" {
                if let val = paramValue(id, spec.name) {
                    values[Bus.nodeAddress(name, spec.name)] = val
                }
            }
        }
        return values
    }

    func applyCueUpdates(_ updates: [String: ParamValue]) {
        guard !updates.isEmpty else { return }
        for (address, val) in updates {
            guard let (name, setting) = Bus.nodeParts(address),
                  let id = graph.snapshot.node(named: name)?.id
            else { continue }
            if let spec = paramSpecs(id).first(where: { $0.name == setting }), spec.fits(val), paramValue(id, setting) != val {
                try? apply(val, to: setting, of: id, recordUndo: false)
            }
        }
        needsPresent = true
    }

    func launchCueDeckColumnIfNeeded(_ cue: CueItem?) {
        guard let col = cue?.deckColumn else { return }
        try? deckLaunchColumn(col, immediate: true)
    }

    static var workspaceKey: String {
        FileManager.default.currentDirectoryPath
    }

    func restoreWorkspaceControlSurface() {
        let key = "krama.controlSurface." + Self.workspaceKey
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(PersistedControlSurface.self, from: data)
        else { return }
        controlSurface.pinned = saved.pinned.map {
            ControlSurfaceState.PinnedControl(nodeName: $0.nodeName, paramName: $0.paramName, alias: $0.alias, bank: $0.bank)
        }
        controlSurface.presentationPanes = Set(saved.presentationPanes)
        if let scope = ControlSurfaceState.Scope(rawValue: saved.scope) {
            controlSurface.scope = scope
        }
    }

    func saveWorkspaceControlSurface() {
        guard config.controlSurfaceRememberWorkspace else { return }
        let key = "krama.controlSurface." + Self.workspaceKey
        let payload = PersistedControlSurface(
            pinned: controlSurface.pinned.map {
                PersistedControlSurface.Pin(nodeName: $0.nodeName, paramName: $0.paramName, alias: $0.alias, bank: $0.bank)
            },
            presentationPanes: Array(controlSurface.presentationPanes).sorted(),
            scope: controlSurface.scope.rawValue
        )
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    struct PersistedControlSurface: Codable {
        struct Pin: Codable {
            var nodeName: String
            var paramName: String
            var alias: String?
            var bank: String?
        }
        var pinned: [Pin]
        var presentationPanes: [String]
        var scope: String
    }

    @discardableResult
    func captureCue(name: String? = nil, fade: Double? = nil, deckColumn: Int? = nil) -> CueItem {
        let resolvedFade = fade ?? config.cueDefaultFade
        let num = cueStack.nextNumber
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (clean?.isEmpty == false) ? clean! : "Cue \(num)"
        let item = CueItem(
            number: num,
            name: title,
            fadeSeconds: max(0, resolvedFade),
            targets: currentCueValues(),
            deckColumn: deckColumn
        )
        cueStack.addCue(item)
        if cueStack.currentIndex == nil { cueStack.currentIndex = cueStack.cues.count - 1 }
        syncCueNodes()
        onDeckChanged?()
        emit("cue_captured", ["number": .number(Double(item.number)), "name": .string(item.name)])
        return item
    }

    var cueClockSeconds: Double {
        isDeterministicClockMode ? masterClock.seconds : CACurrentMediaTime()
    }

    func cueGo(index: Int, fade: Double? = nil) {
        let res = cueStack.go(index: index, now: cueClockSeconds, currentValues: currentCueValues(), fadeOverride: fade)
        applyCueUpdates(res.updates)
        launchCueDeckColumnIfNeeded(res.firedCue)
        syncCueNodes()
        needsPresent = true
        onDeckChanged?()
        if let c = res.firedCue {
            emit("cue_fired", ["number": .number(Double(c.number)), "name": .string(c.name)])
        }
    }

    @discardableResult
    func cueGo(query: String, fade: Double? = nil) throws -> CueItem {
        guard let res = cueStack.go(query: query, now: cueClockSeconds, currentValues: currentCueValues(), fadeOverride: fade),
              let fired = res.firedCue
        else {
            throw CommandError("no cue matching '\(query)'")
        }
        applyCueUpdates(res.updates)
        launchCueDeckColumnIfNeeded(fired)
        syncCueNodes()
        needsPresent = true
        onDeckChanged?()
        emit("cue_fired", ["number": .number(Double(fired.number)), "name": .string(fired.name)])
        return fired
    }

    @discardableResult
    func cueNext() -> CueItem? {
        guard let res = cueStack.next(now: cueClockSeconds, currentValues: currentCueValues()),
              let fired = res.firedCue
        else { return nil }
        applyCueUpdates(res.updates)
        launchCueDeckColumnIfNeeded(fired)
        syncCueNodes()
        needsPresent = true
        onDeckChanged?()
        emit("cue_fired", ["number": .number(Double(fired.number)), "name": .string(fired.name)])
        return fired
    }

    @discardableResult
    func cuePrevious() -> CueItem? {
        guard let res = cueStack.previous(now: cueClockSeconds, currentValues: currentCueValues()),
              let fired = res.firedCue
        else { return nil }
        applyCueUpdates(res.updates)
        launchCueDeckColumnIfNeeded(fired)
        syncCueNodes()
        needsPresent = true
        onDeckChanged?()
        emit("cue_fired", ["number": .number(Double(fired.number)), "name": .string(fired.name)])
        return fired
    }

    func stepCueStack() {
        if let triggers = osc?.drainTriggers(), !triggers.isEmpty {
            for (address, val) in triggers {
                switch address {
                case "/krama/cue/next" where val > 0:
                    _ = cueNext()
                case "/krama/cue/prev" where val > 0:
                    _ = cuePrevious()
                case "/krama/cue/go" where val >= 1:
                    _ = try? cueGo(query: "\(Int(clampingRounded: val, to: 1...10_000))", fade: nil)
                default: break
                }
            }
        }
        guard hasActiveCueActivity else { return }
        let res = cueStack.step(now: cueClockSeconds, busValue: busValue, currentValues: currentCueValues())
        applyCueUpdates(res.updates)
        if let fired = res.firedCue {
            launchCueDeckColumnIfNeeded(fired)
            emit("cue_fired", ["number": .number(Double(fired.number)), "name": .string(fired.name)])
            DispatchQueue.main.async { [weak self] in self?.onDeckChanged?() }
        }
        if !res.updates.isEmpty || res.firedCue != nil || res.completedTransition {
            syncCueNodes()
            if res.completedTransition {
                DispatchQueue.main.async { [weak self] in self?.onDeckChanged?() }
            }
        }
    }

    /// `krm output open [display]`: open an `OutputNode` driving an external display or window.
    func openOutput(target: String = "") throws -> String {
        let trimmedArg = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmedArg.isEmpty ? config.outputDefaultTarget.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedArg
        let normalizedTarget = effective.lowercased() == "window" ? "" : effective
        let label = normalizedTarget.isEmpty ? "window" : normalizedTarget
        let record = NodeRecord(name: graph.snapshot.uniqueName("output:\(label)"), kind: "output",
                                inputs: [Port("in", .texture)], outputs: [Port("out", .texture)],
                                params: ["target": .string(label)])
        let id = try graph.add(record)
        let node = OutputNode(id: id, target: normalizedTarget, context: context)
        node.onWindowClosed = { [weak self] in
            guard let self else { return }
            try? self.graph.setParam(id, "enabled", .bool(false))
            self.emit("setting_changed", ["node": self.nameJSON(id), "setting": .string("enabled"), "old": .bool(true), "new": .bool(false)])
            self.onSelectionChange?()
            self.onPatchbayChanged?()
            self.needsPresent = true
        }
        node.setParam("fullscreen", .bool(config.outputDisplayMode == "borderless"))
        if config.outputTestPattern {
            node.setParam("test_pattern", .bool(true))
        }
        do {
            try placeVisualNode(node, record: record, id: id, autoPublish: false)
        } catch {
            try? graph.remove(id)
            throw error
        }
        return record.name
    }

    var hasActiveOutput: Bool {
        panes.values.contains { $0 is OutputNode }
    }

    var isOutputBlackout: Bool {
        for case let out as OutputNode in panes.values {
            if out.paramValue("blackout") == .bool(true) { return true }
        }
        return false
    }

    func toggleOutputBlackout() {
        let next = !isOutputBlackout
        for (id, node) in panes where node is OutputNode {
            if let name = nodeName(id) {
                _ = try? edit(name, "blackout", next ? "true" : "false")
            }
        }
    }

    func canSendToOutput(_ id: NodeID) -> Bool {
        guard let node = panes[id] else { return false }
        return !(node is TerminalNode || node is CodePane || node is OutputNode)
    }

    func outputSourceIDs() -> Set<NodeID> {
        let outputIDs = Set(panes.compactMap { $0.value is OutputNode ? $0.key : nil })
        guard !outputIDs.isEmpty else { return [] }
        return Set(graph.snapshot.wires.compactMap { wire in
            outputIDs.contains(wire.to) ? wire.from : nil
        })
    }

    /// Re-routes an active Output node to show `nodeName`, or creates an Output window and connects it.
    @discardableResult
    func sendToOutput(named nodeName: String, displayTarget: String = "") throws -> String {
        let srcID = try node(named: nodeName)
        guard canSendToOutput(srcID) else {
            throw CommandError("\(nodeName) does not produce visual output")
        }
        deckProgramOnOutput = false
        if let existing = panes.first(where: { $0.value is OutputNode }) {
            let outName = graph.snapshot.nodes[existing.key]?.name ?? "output"
            if !displayTarget.isEmpty {
                _ = try edit(outName, "display", displayTarget)
            }
            if existing.value.paramValue("enabled") == .bool(false) {
                _ = try edit(outName, "enabled", "true")
            }
            _ = try connect(nodeName, to: outName, input: nil)
            needsPresent = true
            return outName
        } else {
            let outName = try openOutput(target: displayTarget)
            _ = try connect(nodeName, to: outName, input: nil)
            needsPresent = true
            return outName
        }
    }

    /// True while swapping workspaces so closing the final pane does not exit Krama.

    /// Called after context-menu actions so Inspector & Studio reflect changes right away.

    /// `krm pipe '<stage> |> <stage> ...'`: create, wire, edit, and bind a live pipeline.
    func runPipe(expression: String, forceDryRun: Bool = false) throws -> JSONValue {
        let plan: PipePlan
        do { plan = try PipeParser.parse(expression) } catch { throw CommandError("\(error)") }
        let dryRun = forceDryRun || plan.dryRun
        if dryRun {
            return .object([
                "dry_run": .bool(true),
                "stages": .array(plan.stages.enumerated().map { idx, stage in
                    .object([
                        "index": .number(Double(idx)),
                        "kind": .string(stage.kind.rawValue),
                        "target": .string(stage.target),
                        "flags": .object(stage.flags.mapValues(JSONValue.string)),
                        "bindings": .array(stage.bindings.map { .string("\($0.param)=\($0.address)") }),
                    ])
                }),
            ])
        }

        var createdNodes: [String] = []
        var createdWires: [String] = []
        var appliedEdits: [String] = []
        var appliedPatches: [String] = []

        for (index, stage) in plan.stages.enumerated() {
            let nodeName: String
            switch stage.kind {
            case .file, .image, .video, .audio, .shader, .isf, .model:
                let path = (stage.target as NSString).expandingTildeInPath
                nodeName = try preview(path: path)
            case .app:
                nodeName = try captureWindow(target: stage.target)
            case .web:
                nodeName = try openWeb(target: stage.target)
            case .syphonIn:
                nodeName = try openSyphonIn(server: stage.target)
            case .syphonOut:
                nodeName = try openSyphonOut(serverName: stage.target)
            case .ndiIn:
                nodeName = try openNDIIn(source: stage.target)
            case .ndiOut:
                nodeName = try openNDIOut(streamName: stage.target)
            case .mix:
                nodeName = try openMix(targetName: stage.target)
            case .blend:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let modeMatch = BlendMode.from(label: target)
                nodeName = try addPhase7Node(kind: "blend", name: (target.isEmpty || modeMatch != nil) ? nil : target)
                if let modeMatch, stage.flags["mode"] == nil {
                    _ = try edit(nodeName, "mode", modeMatch.label)
                }
            case .mask:
                nodeName = try addPhase7Node(kind: "mask", name: stage.target.isEmpty ? nil : stage.target)
            case .color:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let isHex = KramaCore.RGBColor(hex: target) != nil
                nodeName = try addPhase7Node(kind: "color", name: (target.isEmpty || isHex) ? nil : target)
                if isHex, stage.flags["color"] == nil {
                    _ = try edit(nodeName, "color", target)
                }
            case .surface:
                nodeName = try openSurface(aspect: stage.target)
            case .cue:
                nodeName = try openCueNode(targetName: stage.target)
            case .output:
                nodeName = try openOutput(target: stage.target)
            case .vision:
                nodeName = try addPhase7Node(kind: "vision", name: stage.target)
            case .shape2d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let shapeNames = ["circle", "rectangle", "rect", "polygon", "poly", "ring", "arc", "line", "star"]
                let isShape = shapeNames.contains(target.lowercased())
                nodeName = try addPhase7Node(kind: "shape2d", name: (target.isEmpty || isShape) ? nil : target)
                if isShape, stage.flags["shape"] == nil {
                    _ = try edit(nodeName, "shape", target)
                }
            case .shape3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let shapeNames = ["box", "cube", "sphere", "icosphere", "plane", "cylinder", "cone", "torus", "capsule", "polyhedron"]
                let isShape = shapeNames.contains(target.lowercased())
                nodeName = try addPhase7Node(kind: "shape3d", name: (target.isEmpty || isShape) ? nil : target)
                if isShape, stage.flags["shape"] == nil {
                    _ = try edit(nodeName, "shape", target)
                }
            case .text3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "text3d", name: nil)
                if !target.isEmpty, stage.flags["text"] == nil {
                    _ = try edit(nodeName, "text", target)
                }
            case .displace3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "displace3d", name: target.isEmpty ? nil : target)
            case .trail3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "trail3d", name: target.isEmpty ? nil : target)
            case .raymarch:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let sceneMatch = RaymarchNode.SDFScene.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "raymarch", name: (target.isEmpty || sceneMatch != nil) ? nil : target)
                if let sceneMatch, stage.flags["scene"] == nil {
                    _ = try edit(nodeName, "scene", sceneMatch.rawValue)
                }
            case .outline:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "outline", name: target.isEmpty ? nil : target)
            case .merge3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "merge3d", name: target.isEmpty ? nil : target)
            case .clone:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let modeMatch = CloneNode.CloneMode.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "clone", name: (target.isEmpty || modeMatch != nil) ? nil : target)
                if let modeMatch, stage.flags["mode"] == nil {
                    _ = try edit(nodeName, "mode", modeMatch.rawValue)
                }
            case .array3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "array3d", name: target.isEmpty ? nil : target)
            case .particles3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let shapeMatch = Particles3DNode.EmitterShape.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "particles3d", name: (target.isEmpty || shapeMatch != nil) ? nil : target)
                if let shapeMatch, stage.flags["emitter_shape"] == nil {
                    _ = try edit(nodeName, "emitter_shape", shapeMatch.rawValue)
                }
            case .cam3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let modeMatch = Camera3DDescriptor.Mode.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "cam3d", name: (target.isEmpty || modeMatch != nil) ? nil : target)
                if let modeMatch, stage.flags["mode"] == nil {
                    _ = try edit(nodeName, "mode", modeMatch.rawValue)
                }
            case .light3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let lightMatch = Light3DDescriptor.Kind.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "light3d", name: (target.isEmpty || lightMatch != nil) ? nil : target)
                if let lightMatch, stage.flags["type"] == nil {
                    _ = try edit(nodeName, "type", lightMatch.rawValue)
                }
            case .env3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let envMatch = Environment3DDescriptor.Preset.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "env3d", name: (target.isEmpty || envMatch != nil) ? nil : target)
                if let envMatch, stage.flags["preset"] == nil {
                    _ = try edit(nodeName, "preset", envMatch.rawValue)
                }
            case .mat3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "mat3d", name: target.isEmpty ? nil : target)
            case .pointmat:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "pointmat", name: target.isEmpty ? nil : target)
            case .render3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "render3d", name: target.isEmpty ? nil : target)
            case .pass3d:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let passMatch = PassNode.PassKind.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "pass3d", name: (target.isEmpty || passMatch != nil) ? nil : target)
                if let passMatch, stage.flags["pass"] == nil {
                    _ = try edit(nodeName, "pass", passMatch.rawValue)
                }
            case .splat:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                if !target.isEmpty, FileManager.default.isReadableFile(atPath: target) {
                    nodeName = try preview(path: target)
                } else {
                    nodeName = try addPhase7Node(kind: "splat", name: target.isEmpty ? nil : target)
                }
            case .draft:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let viewMatch = DraftNode.DraftView.allCases.first { $0.rawValue.caseInsensitiveCompare(target) == .orderedSame }
                nodeName = try addPhase7Node(kind: "draft", name: (target.isEmpty || viewMatch != nil) ? nil : target)
                if let viewMatch, stage.flags["view"] == nil {
                    _ = try edit(nodeName, "view", viewMatch.rawValue)
                }
            case .stage:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "stage", name: target.isEmpty ? nil : target)
            case .noise:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let isAlgo = ["perlin", "simplex", "cellular"].contains(target.lowercased())
                nodeName = try addPhase7Node(kind: "noise", name: (target.isEmpty || isAlgo) ? nil : target)
                if isAlgo, stage.flags["algorithm"] == nil {
                    _ = try edit(nodeName, "algorithm", target.lowercased())
                }
            case .ramp:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let isType = ["horizontal", "vertical", "radial", "circular"].contains(target.lowercased())
                nodeName = try addPhase7Node(kind: "ramp", name: (target.isEmpty || isType) ? nil : target)
                if isType, stage.flags["type"] == nil {
                    _ = try edit(nodeName, "type", target.lowercased())
                }
            case .feedback:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "feedback", name: target.isEmpty ? nil : target)
            case .transform:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "transform", name: target.isEmpty ? nil : target)
            case .level:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "level", name: target.isEmpty ? nil : target)
            case .blur:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "blur", name: target.isEmpty ? nil : target)
            case .switchNode:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "switch", name: target.isEmpty ? nil : target)
            case .displace:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "displace", name: target.isEmpty ? nil : target)
            case .edge:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "edge", name: target.isEmpty ? nil : target)
            case .key:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "key", name: target.isEmpty ? nil : target)
            case .lut:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let isCubeFile = target.lowercased().hasSuffix(".cube")
                nodeName = try addPhase7Node(kind: "lut", name: (target.isEmpty || isCubeFile) ? nil : target)
                if isCubeFile {
                    _ = try? edit(nodeName, "file", target)
                }
            case .audioBands:
                let target = stage.target.trimmingCharacters(in: .whitespacesAndNewlines)
                nodeName = try addPhase7Node(kind: "audio-bands", name: target.isEmpty ? nil : target)
            case .group:
                nodeName = try addPhase7Node(kind: "mix", name: stage.target)
            }
            createdNodes.append(nodeName)

            if index > 0 {
                let wireResult = try connect(createdNodes[index - 1], to: nodeName, input: stage.flags["input"])
                if case .string(let desc) = wireResult { createdWires.append(desc) }
            }

            for (key, value) in stage.flags.sorted(by: { $0.key < $1.key }) where key != "input" {
                _ = try edit(nodeName, key, value)
                appliedEdits.append("\(nodeName).\(key)=\(value)")
            }

            for binding in stage.bindings {
                let sourceExpr: String
                if binding.address.hasPrefix("/audio/"),
                   binding.address.dropFirst("/audio/".count).contains("/") == false,
                   firstAudioName != nil {
                    sourceExpr = "audio." + binding.address.dropFirst("/audio/".count)
                } else {
                    sourceExpr = binding.address
                }
                let patchResult = try patch("\(sourceExpr) -> \(nodeName).\(binding.param)",
                                            range: nil, curve: nil, smooth: nil, invert: false)
                if case .string(let desc) = patchResult { appliedPatches.append(desc) }
            }
        }

        return .object([
            "nodes": .array(createdNodes.map(JSONValue.string)),
            "wires": .array(createdWires.map(JSONValue.string)),
            "edits": .array(appliedEdits.map(JSONValue.string)),
            "patches": .array(appliedPatches.map(JSONValue.string)),
        ])
    }

    /// The node kind that can show this file, judged by its extension; nil if none can.
    static func previewKind(for url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if VideoNode.supportedExtensions.contains(ext) { return "video" }
        if AudioNode.supportedExtensions.contains(ext) { return "audio" }
        if let kind = DocumentNode.kinds[ext] { return kind.rawValue }  // text, markdown, pdf
        if WebNode.supportedFileExtensions.contains(ext) { return "web" }  // html, htm, json
        if ["css", "js", "mjs", "cjs"].contains(ext) { return "code" }
        if ShaderNode.supportedExtensions.contains(ext) { return "shader" }
        if ext == "cube" { return "lut" }
        if ext == "splat" || (ext == "ply" && SplatNode.isGaussianSplatPLY(url)) { return "splat" }
        if Model3DNode.supportedExtensions.contains(ext) { return "model" }
        if ImageNode.supportedExtensions.contains(ext) { return "image" }
        if ext == "pd" { return "pd" }
        return nil
    }

}
