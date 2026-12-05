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
    // MARK: Patches (the parameter bus, KRAMA_SPEC.md sections 6.4, 6.5)

    /// Every MIDI device on the Mac (nil if CoreMIDI could not start).
    /// Connected gamepads and HID controllers (`/gamepad/<device>/<control>`).
    /// Virtual 1-to-many macro controls (`/macro/<name>`, 0...1).
    /// Engine-level frame-locked master transport clock driving shaders, signal nodes, LFOs, and decks.
    /// The clock's tempo, for `clock.beat` and `clock.bar` (`krm tempo`).
    var bpm: Double {
        get { masterClock.bpm }
        set { masterClock.bpm = newValue }
    }

    /// OSC on this Mac only (config `[osc]`); nil while its port could not be opened.
    /// The last value sent to each `/osc/...` target, so only changes go out.

    /// Open the OSC port from the config, again only when the listening port changed.
    func startOSC() {
        let inPort = UInt16(config.oscInPort), outPort = UInt16(config.oscOutPort)
        if let osc, osc.inPort == inPort { osc.outPort = outPort; return }
        osc = nil  // the old port closes before the new one opens
        do { osc = try OSCLink(inPort: inPort, outPort: outPort); oscProblem = nil } catch { oscProblem = "\(error)" }
        oscSent = [:]
    }

    /// Starts or restarts the Phase 10 OSCQuery HTTP/JSON server exposing Krama's live parameter tree.
    func startOSCQuery() {
        guard config.oscQueryEnabled else {
            stopOSCQuery()
            return
        }
        let targetPort = UInt16(config.oscQueryPort)
        let currentOscInPort = UInt16(config.oscInPort)
        if let srv = oscQueryServer, srv.isRunning, srv.requestedPort == targetPort { return }
        stopOSCQuery()
        let srv = OSCQueryServer(
            port: targetPort,
            oscPortProvider: { [weak self] in
                if Thread.isMainThread {
                    return MainActor.assumeIsolated { UInt16(self?.config.oscInPort ?? Int(currentOscInPort)) }
                }
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { UInt16(self?.config.oscInPort ?? Int(currentOscInPort)) }
                }
            },
            treeProvider: { [weak self] in
                if Thread.isMainThread {
                    return MainActor.assumeIsolated { self?.buildOSCQueryTree() ?? OSCQueryNode(fullPath: "/") }
                }
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self?.buildOSCQueryTree() ?? OSCQueryNode(fullPath: "/") }
                }
            }
        )
        do {
            try srv.start()
            oscQueryServer = srv
            oscQueryProblem = nil
        } catch {
            oscQueryServer = nil
            oscQueryProblem = "\(error)"
        }
    }

    func stopOSCQuery() {
        oscQueryServer?.stop()
        oscQueryServer = nil
    }

    var oscQueryStatus: String {
        if !config.oscQueryEnabled { return "Disabled in Settings › Connections" }
        if let oscQueryProblem { return oscQueryProblem }
        if let srv = oscQueryServer, srv.isRunning {
            return "Serving parameter tree at http://127.0.0.1:\(srv.port)/ (OSC UDP port \(config.oscInPort))."
        }
        return "Stopped"
    }

    func buildOSCQueryTree() -> OSCQueryNode {
        var snapshots: [OSCQueryParamSnapshot] = []
        for id in allPanes {
            guard let rec = graph.snapshot.nodes[id], rec.kind != "terminal", rec.kind != "code" else { continue }
            for spec in paramSpecs(id) {
                snapshots.append(OSCQueryParamSnapshot(
                    nodeName: rec.name,
                    paramName: spec.name,
                    summary: spec.summary,
                    kind: spec.kind,
                    value: paramValue(id, spec.name)
                ))
            }
        }
        return OSCQueryTreeBuilder.buildRoot(params: snapshots, macros: macros, bpm: bpm)
    }

    /// For Settings and errors: what OSC is doing.
    var oscStatus: String {
        oscProblem ?? "Listening on 127.0.0.1 port \(config.oscInPort); sending to 127.0.0.1 port \(config.oscOutPort). This Mac only."
    }

    /// What `midi.cc1` means: the device moved most recently, else the first connected one.
    var defaultMIDIDevice: String? {
        midi.flatMap { m in m.moved.first.flatMap { Bus.midiDevice($0) } ?? m.devices.first }
    }
    /// What `gamepad.lx` means: the controller moved most recently, else the first connected one, else `pad1`.
    var defaultGamepadDevice: String? {
        gamepad.moved.first.flatMap { Bus.gamepadDevice($0) } ?? gamepad.devices.first ?? "pad1"
    }
    /// Drawing settings (opacity, tint...) set by a patch this frame. They are not written to
    /// the graph, so undo is not flooded; unpatching shows the graph's value again.

    /// The first audio pane: what `audio.bass` means.
    var firstAudioName: String? {
        allPanes.first { panes[$0] is AudioNode }.flatMap { graph.snapshot.nodes[$0]?.name }
    }

    /// Resolves a setting name to its `ParamSpec` and, for `.r`/`.g`/`.b`/`.a` sub-targets of a `.color`
    /// parameter, the channel character (`"r"`, `"g"`, `"b"`, or `"a"`).
    func resolveParam(_ id: NodeID, _ setting: String) -> (spec: ParamSpec, channel: Character?)? {
        let specs = paramSpecs(id)
        if let spec = specs.first(where: { $0.name == setting }) { return (spec, nil) }
        guard setting.count > 2 else { return nil }
        let suffix = setting.suffix(2)
        guard suffix == ".r" || suffix == ".g" || suffix == ".b" || suffix == ".a", let ch = suffix.last else { return nil }
        let baseName = String(setting.dropLast(2))
        guard let spec = specs.first(where: { $0.name == baseName }), spec.kind == .color else { return nil }
        return (spec, ch)
    }

    /// Current 0...1 channel (`.r`/`.g`/`.b`/`.a`) or hue (`channel == nil`) value of a `.color` parameter.
    func normalizedColor(_ value: ParamValue?, channel: Character?) -> Double? {
        guard case .string(let hex)? = value, let c = KramaCore.RGBColor(hex: hex) else { return nil }
        switch channel {
        case "r": return c.r
        case "g": return c.g
        case "b": return c.b
        case "a": return c.a
        case nil:
            return Double(NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1).hueComponent)
        default: return nil
        }
    }

    /// A setting's current normalized 0...1 value, supporting `.color` hue and `<color>.r/.g/.b/.a`.
    func normalizedSetting(_ id: NodeID, _ setting: String) -> Double? {
        guard let resolved = resolveParam(id, setting) else { return nil }
        if resolved.channel != nil || resolved.spec.kind == .color {
            return normalizedColor(paramValue(id, resolved.spec.name), channel: resolved.channel)
        }
        return normalized(resolved.spec, paramValue(id, resolved.spec.name))
    }

    /// Applies a 0...1 modulation value to a `.color` parameter's RGBA channel or hue.
    func updatedColorValue(id: NodeID, baseName: String, channel: Character?,
                                   unitValue: Double, range: ClosedRange<Double>?) -> ParamValue {
        let r = range ?? (0...1)
        let mapped = min(max(r.lowerBound + unitValue * (r.upperBound - r.lowerBound), 0), 1)
        var cur: KramaCore.RGBColor = {
            if case .string(let hex)? = paramValue(id, baseName), let c = KramaCore.RGBColor(hex: hex) { return c }
            return KramaCore.RGBColor(r: 1, g: 1, b: 1, a: 1)
        }()
        if let channel {
            switch channel {
            case "r": cur.r = mapped
            case "g": cur.g = mapped
            case "b": cur.b = mapped
            case "a": cur.a = mapped
            default: break
            }
            return .string(cur.hex)
        }
        let ns = NSColor(srgbRed: cur.r, green: cur.g, blue: cur.b, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let useS = s < 0.05 ? 0.85 : s
        let useB = b < 0.05 ? 1.0 : b
        let out = NSColor(hue: mapped, saturation: useS, brightness: useB, alpha: 1).usingColorSpace(.sRGB) ?? ns
        return .string(KramaCore.RGBColor(r: out.redComponent, g: out.greenComponent, b: out.blueComponent, a: cur.a).hex)
    }

    /// A setting's value as 0...1 within its range (switches 0 or 1, choices by position).
    func normalized(_ spec: ParamSpec, _ value: ParamValue?) -> Double? {
        switch (spec.kind, value) {
        case (.number(let r), .float(let v)?): return (v - r.lowerBound) / (r.upperBound - r.lowerBound)
        case (.bool, .bool(let on)?): return on ? 1 : 0
        case (.choice(let options), .string(let s)?):
            return options.count > 1 ? Double(options.firstIndex(of: s) ?? 0) / Double(options.count - 1) : 0
        case (.color, _):
            return normalizedColor(value, channel: nil)
        default: return nil
        }
    }


    /// The current 0...1 value at a bus address, or nil if nothing is there.
    func busValue(_ address: String) -> Double? {
        if let sig = signalBusValue(address) { return sig }
        if address == "/time/master/seconds" { return masterClock.seconds }
        if address == "/time/master/beats" { return masterClock.beatsTotal }
        if address == "/time/master/frame" { return Double(masterClock.frameIndex) }
        if address == "/time/master/delta" { return masterClock.deltaSeconds }
        if address.hasPrefix("/clock/") {
            let snap = externalClock.snapshot(at: ProcessInfo.processInfo.systemUptime, internalClock: masterClock)
            switch address {
            case "/clock/bpm": return snap.bpm
            case "/clock/locked": return snap.locked ? 1.0 : 0.0
            case "/clock/beats": return snap.beats
            case "/clock/phase": return snap.beatPhase
            case "/clock/bar_phase": return snap.barPhase
            case "/clock/timecode": return snap.timecodeSeconds
            case "/clock/link/peers": return Double(snap.linkPeers)
            default: break
            }
        }
        if address.hasPrefix("/midi/") { return midi?.value(address) }
        if address.hasPrefix("/gamepad/") { return gamepad.value(address) }
        if let name = Bus.macroName(address) { return macros[name] }
        if address.hasPrefix("/osc/") { return osc?.value(address) }
        if address.hasPrefix("/mqtt/") { return mqtt.value(address) }
        if address.hasPrefix("/serial/") { return serialIO.value(address) }
        if address.hasPrefix("/timeline/") {
            let key = String(address.dropFirst("/timeline/".count))
            return lastTimelineNamedValues[key] ?? lastTimelineTrackValues[address]
        }
        if address.hasPrefix("/mcp/") { return mcpBusValuesProvider?(address) }
        if address.hasPrefix("/web/") {
            let trimmed = String(address.dropFirst("/web/".count))
            if let slash = trimmed.lastIndex(of: "/") {
                let name = String(trimmed[..<slash])
                let channel = String(trimmed[trimmed.index(after: slash)...])
                if let id = graph.snapshot.node(named: name)?.id,
                   let web = panes[id] as? WebNode {
                    return web.emittedSignals[channel]
                }
            }
        }
        if let value = Signals.value(at: address, time: masterClock.seconds, bpm: bpm) { return value }
        if let (name, setting) = Bus.nodeParts(address), let id = graph.snapshot.node(named: name)?.id,
           let value = normalizedSetting(id, setting) {
            return value
        }
        let parts = address.split(separator: "/", omittingEmptySubsequences: false)  // "", "audio", name..., band
        if parts.count >= 4, parts[1] == "audio", let band = parts.last {
            let name = parts[2..<(parts.count - 1)].joined(separator: "/")
            if let id = graph.snapshot.node(named: name)?.id, let level = (panes[id] as? AudioNode)?.signals[String(band)] {
                let raw = min(max(Double(level) * config.audioGain, 0), 1)
                let alpha = min(max(config.audioSmoothing, 0), 0.95)
                guard alpha > 0 else { return raw }
                let prev = smoothedAudio[address] ?? raw
                let next = prev * alpha + raw * (1 - alpha)
                smoothedAudio[address] = next
                return next
            }
        }
        return nil
    }

    /// Runs the patches and external outputs (Syphon/NDI) while no frames are drawn
    /// (the window hidden or covered stops the display link), so OSC out, shaders, and
    /// TouchDesigner/NDI feeds keep running when Krama is behind another window.
    /// Activity token keeping timers un-throttled when Krama's window is occluded.
    /// True after offscreen background rendering, so the canvas repaints once uncovered.
    /// When the display link last asked for a frame.

    var hasPendingSyphonClient: Bool {
        var triggered = false
        for pub in syphonPublishers.values {
            if pub.consumeClientConnectedTrigger() { triggered = true }
        }
        if allPanes.contains(where: { flag($0, "publish_syphon") && syphonPublishers[$0] == nil && panes[$0]?.outputTexture != nil }) {
            triggered = true
        }
        return triggered
    }

    var hasActiveExternalOutputs: Bool {
        allPanes.contains { id in
            flag(id, "publish_syphon") || panes[id] is SyphonOutNode || panes[id] is NDIOutNode
        }
    }

    /// Send `shader_error` / `shader_fixed` when a shader's compile error appears, changes or
    /// goes. Shaders reload on their own timer, frames or not, so this is checked here too.
    func reportShaderErrors() {
        guard onEvent != nil else { return }
        for (id, pane) in panes {
            guard let shader = pane as? ShaderNode, reportedErrors[id] != shader.errorRevision else { continue }
            if reportedErrors[id] != nil || shader.errorText != nil {
                emit(shader.errorText == nil ? "shader_fixed" : "shader_error",
                     ["name": nameJSON(id), "error": shader.errorText.map { .string($0) } ?? .null])
            }
            reportedErrors[id] = shader.errorRevision
        }
    }

    func runPatchesWithoutFrames() {
        guard lastFrameTick.map({ CACurrentMediaTime() - $0 > 0.05 }) ?? true else { return }  // frames run them
        runPatches()
        midiArrivals = []  // no frame will show these: not a latency sample
        guard hasActiveExternalOutputs || !syphonPublishers.isEmpty || hasActiveDeckActivity || hasActiveCueActivity || timeline.isPlaying || externalClock.source != .internal
                || patchbayState.activeLens == .patchbay || patchbayState.activeLens == .stage3d || !patchbayState.pinnedToGlass.isEmpty else { return }
        let syphonTriggered = hasPendingSyphonClient
        guard needsPresent || syphonTriggered || hasActiveDeckActivity || hasActiveCueActivity || timeline.isPlaying || externalClock.source != .internal || panes.values.contains(where: { $0.needsRender }),
              let commandBuffer = context.queue.makeCommandBuffer() else { return }
        needsPresent = false
        offscreenRenderedSinceDraw = true
        renderNodes(commandBuffer)
        stepShowDeck(commandBuffer)
        encodeLiveThumbnails(on: commandBuffer)
        commandBuffer.commit()
    }

    func unboundedPatchSources() -> Set<String> {
        var set: Set<String> = []
        for rec in graph.snapshot.nodes.values {
            if rec.kind == "time" {
                set.insert("/sig/\(rec.name)/out")
            } else if rec.kind == "value" || rec.kind == "random" {
                let lo: Double = { if case .float(let v)? = rec.params["min"] { return v }; return 0 }()
                let hi: Double = { if case .float(let v)? = rec.params["max"] { return v }; return 1 }()
                if lo < 0 || hi > 1 {
                    set.insert("/sig/\(rec.name)/out")
                }
            }
        }
        return set
    }

    func playTransport() {
        masterClock.play()
        needsPresent = true
        emit("transport_changed", transportJSON())
    }

    func pauseTransport() {
        masterClock.pause()
        emit("transport_changed", transportJSON())
    }

    func toggleTransport() {
        _ = masterClock.toggle()
        needsPresent = true
        emit("transport_changed", transportJSON())
    }

    func setTransportSpeed(_ speed: Double) {
        masterClock.speed = speed
        emit("transport_changed", transportJSON())
    }

    func seekTransport(_ seconds: Double) {
        masterClock.seek(seconds: seconds)
        evaluateSignalNodes()
        needsPresent = true
        emit("transport_changed", transportJSON())
    }

    func resetMasterClock() {
        masterClock.reset()
        evaluateSignalNodes()
        needsPresent = true
        emit("transport_changed", transportJSON())
    }

    func transportJSON() -> [String: JSONValue] {
        [
            "playing": .bool(masterClock.isPlaying),
            "seconds": .number((masterClock.seconds * 1000).rounded() / 1000),
            "delta": .number((masterClock.deltaSeconds * 10000).rounded() / 10000),
            "frame": .number(Double(masterClock.frameIndex)),
            "speed": .number(masterClock.speed),
            "bpm": .number(masterClock.bpm),
            "beats_total": .number((masterClock.beatsTotal * 1000).rounded() / 1000),
            "beat_phase": .number((masterClock.beatPhase * 1000).rounded() / 1000),
            "bar_phase": .number((masterClock.barPhase * 1000).rounded() / 1000),
        ]
    }

    /// Attaches the LTC audio decoder tap to the selected AudioNode/AudioBandsNode (or first open one)
    /// whenever `externalClock.source == .ltc`, and detaches taps from all others.
    func refreshLTCAudioTap() {
        let wantLTC = (externalClock.source == .ltc)
        let targetName = externalClock.ltcNodeName
        var attached = false
        let extClock = externalClock

        for (id, pane) in panes {
            let name = graph.snapshot.nodes[id]?.name ?? ""
            let matchesTarget = targetName == nil || targetName == "" || name.caseInsensitiveCompare(targetName!) == .orderedSame
            if let audio = pane as? AudioNode {
                if wantLTC && !attached && matchesTarget {
                    audio.setLTCTap { buf, sr in
                        extClock.feedLTCSamples(buf, sampleRate: sr, hostTime: ProcessInfo.processInfo.systemUptime)
                    }
                    attached = true
                } else {
                    audio.setLTCTap(nil)
                }
            } else if let bands = pane as? AudioBandsNode {
                if wantLTC && !attached && matchesTarget {
                    bands.setLTCTap { buf, sr in
                        extClock.feedLTCSamples(buf, sampleRate: sr, hostTime: ProcessInfo.processInfo.systemUptime)
                    }
                    attached = true
                } else {
                    bands.setLTCTap(nil)
                }
            }
        }
    }

    func setClockSource(_ source: ClockSource) {
        externalClock.source = source
        lastExternalClockLocked = false
        refreshLTCAudioTap()
        needsPresent = true
        emit("clock_changed", clockStatusObject())
        onDeckChanged?()
    }

    func clockSnapshot() -> ExternalClockEngine.Snapshot {
        externalClock.snapshot(at: ProcessInfo.processInfo.systemUptime, internalClock: masterClock)
    }

    func clockStatusObject() -> [String: JSONValue] {
        let snap = clockSnapshot()
        return [
            "source": .string(snap.source.rawValue),
            "label": .string(snap.source.label),
            "locked": .bool(snap.locked),
            "playing": .bool(snap.isPlaying),
            "bpm": .number((snap.bpm * 100).rounded() / 100),
            "beats": .number((snap.beats * 1000).rounded() / 1000),
            "beat_phase": .number((snap.beatPhase * 1000).rounded() / 1000),
            "bar_phase": .number((snap.barPhase * 1000).rounded() / 1000),
            "timecode": .string(snap.timecode.formatted),
            "timecode_rate": .string(snap.timecode.rate.label),
            "timecode_seconds": .number((snap.timecodeSeconds * 1000).rounded() / 1000),
            "timecode_offset": .number(snap.timecodeOffset),
            "lock_timeline": .bool(snap.lockTimeline),
            "midi_clock_out": .bool(snap.midiClockOut),
            "ltc_node": snap.ltcNodeName.map(JSONValue.string) ?? .null,
            "link_peers": .number(Double(snap.linkPeers)),
            "link_helper_running": .bool(snap.linkHelperRunning),
            "status": .string(snap.statusText),
        ]
    }

    /// Synchronizes MasterClock, Timeline, and optional MIDI Clock Out with `externalClock` each frame.
    func syncExternalClock() {
        let snap = clockSnapshot()
        if snap.locked != lastExternalClockLocked {
            lastExternalClockLocked = snap.locked
            emit("clock_changed", clockStatusObject())
            DispatchQueue.main.async { [weak self] in self?.onDeckChanged?() }
        }

        switch snap.source {
        case .internal:
            break
        case .midiClock, .abletonLink:
            if snap.locked {
                if abs(masterClock.bpm - snap.bpm) > 0.05 {
                    masterClock.bpm = snap.bpm
                }
                if masterClock.isPlaying != snap.isPlaying {
                    if snap.isPlaying { masterClock.play() } else { masterClock.pause() }
                }
                if snap.lockTimeline {
                    if timeline.isPlaying != snap.isPlaying {
                        timeline.isPlaying = snap.isPlaying
                        if snap.isPlaying { lastTimelineTick = CACurrentMediaTime() }
                        syncTimelineNodes()
                    }
                }
            }
        case .mtc, .ltc:
            if snap.locked {
                if abs(masterClock.seconds - snap.timecodeSeconds) > 0.002 {
                    masterClock.seek(seconds: snap.timecodeSeconds)
                }
                if snap.lockTimeline && !timeline.isRecording {
                    let target = min(max(0, snap.timecodeSeconds), timeline.duration)
                    if abs(timeline.playhead - target) > 1e-4 {
                        timeline.playhead = target
                        let eval = timeline.evaluateCurrentTracks()
                        applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                        syncTimelineNodes()
                        needsPresent = true
                    }
                }
            }
        }

        // Optional MIDI Clock Out (24 PPQN) driven from Krama's Master Clock
        if externalClock.midiClockOut {
            if midiClockOutput == nil { midiClockOutput = try? MIDIOutput() }
            if let out = midiClockOutput {
                if masterClock.isPlaying != lastMIDIClockOutPlaying {
                    out.sendSystemRealtime(masterClock.isPlaying ? 0xFA : 0xFC, destination: "All")
                    lastMIDIClockOutPlaying = masterClock.isPlaying
                }
                if masterClock.isPlaying {
                    let tick = Int64(floor(masterClock.beatsTotal * 24.0))
                    if lastMIDIClockOutTick < 0 {
                        lastMIDIClockOutTick = tick
                    } else if tick > lastMIDIClockOutTick {
                        let steps = min(Int(tick - lastMIDIClockOutTick), 4)
                        for _ in 0..<steps { out.sendSystemRealtime(0xF8, destination: "All") }
                        lastMIDIClockOutTick = tick
                    }
                } else {
                    lastMIDIClockOutTick = -1
                }
            }
        } else {
            lastMIDIClockOutTick = -1
            lastMIDIClockOutPlaying = false
        }
    }

    /// Run every patch once; called each frame before drawing.
    func runPatches(deterministicDelta: Double? = nil) {
        let now = CACurrentMediaTime()
        let seconds: Double
        if let deterministicDelta {
            seconds = deterministicDelta
        } else {
            masterClock.tick(hostTime: now)
            seconds = lastPatchTick.map { now - $0 } ?? 0
            lastPatchTick = now
        }
        syncExternalClock()
        evaluateSignalNodes()
        stepCueStack()
        // When locked directly to external SMPTE timecode (MTC/LTC), `syncExternalClock()` drives playhead
        let timecodeDrivesTimeline = externalClock.lockTimeline
            && externalClock.source.isTimecode
            && clockSnapshot().locked
        if !timecodeDrivesTimeline {
            stepTimeline(deterministicDelta: deterministicDelta)
        }
        guard !patches.patches.isEmpty else {
            if deterministicDelta == nil { lastPatchTick = nil }
            return
        }
        let unbounded = unboundedPatchSources()
        let midiChanges = (deterministicDelta == nil && patches.patches.contains { $0.source.hasPrefix("/midi/") }) ? midi?.changes ?? [:] : [:]
        for (patch, value) in patches.step(seconds: seconds, unboundedSources: unbounded, value: busValue) {
            if deterministicDelta == nil, let changed = midiChanges[patch.source], countedMIDI[patch.source] != changed {  // a new MIDI value reaches a setting
                countedMIDI[patch.source] = changed
                midiArrivals.append(now - Date().timeIntervalSince(changed))
            }
            if patch.target.hasPrefix("/osc/") {  // out as OSC: a setting's own value unless a range is given
                let range = patch.range ?? numberRange(patch.source) ?? 0...1
                let v = Float(range.lowerBound + value * (range.upperBound - range.lowerBound))
                if oscSent[patch.target] != v { oscSent[patch.target] = v; osc?.send(String(patch.target.dropFirst("/osc".count)), v) }
                continue
            }
            if let macro = Bus.macroName(patch.target) {
                let prevMacro = macros[macro]
                macros[macro] = value
                if timeline.isRecording && timeline.isPlaying && prevMacro != value {
                    let addr = "/macro/\(macro)"
                    if timeline.recordSample(address: addr, name: "macro.\(macro)", value: value, minValue: 0, maxValue: 1) {
                        timelineManualOverrides.insert(addr)
                    }
                }
                continue
            }
            guard let (name, setting) = Bus.nodeParts(patch.target), let id = graph.snapshot.node(named: name)?.id,
                  let resolved = resolveParam(id, setting) else { continue }
            let spec = resolved.spec
            let result: ParamValue
            if let ch = resolved.channel {
                result = updatedColorValue(id: id, baseName: spec.name, channel: ch, unitValue: value, range: patch.range)
            } else {
                switch spec.kind {
                case .number(let r):
                    if spec.unbounded && patch.range == nil
                        && (patch.source.hasPrefix("/time/master/") || unbounded.contains(patch.source)) {
                        result = .float(spec.snapped(value))
                    } else {
                        let range = patch.range ?? r
                        let raw = range.lowerBound + value * (range.upperBound - range.lowerBound)
                        guard raw.isFinite else { continue }
                        let bounded = spec.unbounded ? raw : min(max(raw, r.lowerBound), r.upperBound)
                        result = .float(spec.snapped(bounded))
                    }
                case .bool: result = .bool(value >= 0.5)
                case .choice(let options):
                    guard !options.isEmpty, value.isFinite else { continue }
                    let unit = min(max(value, 0), 1)
                    result = .string(options[min(Int(unit * Double(options.count)), options.count - 1)])
                case .color:
                    result = updatedColorValue(id: id, baseName: spec.name, channel: nil, unitValue: value, range: patch.range)
                case .text:
                    continue
                }
            }
            let isSignalKind = SignalNodeEngine.signalNodeKinds.contains(graph.snapshot.nodes[id]?.kind ?? "")
            let changed: Bool
            if isSignalKind || (ParamSpec.drawingDefaults[spec.name] != nil && !isNodeOwnedParam(id, spec.name)) {
                changed = patched[id]?[spec.name] != result
                patched[id, default: [:]][spec.name] = result
            } else if panes[id]?.paramValue(spec.name) != result {
                changed = true
                panes[id]?.setParam(spec.name, result)
            } else {
                changed = false
            }
            if changed && timeline.isRecording && timeline.isPlaying {
                recordLiveParameterGesture(nodeID: id, param: setting, value: result)
            }
        }
        needsPresent = true
    }

    /// A number setting's range from its `/node/...` address; nil for anything else.
    func numberRange(_ address: String) -> ClosedRange<Double>? {
        guard let (name, setting) = Bus.nodeParts(address), let id = graph.snapshot.node(named: name)?.id,
              case .number(let r)? = paramSpecs(id).first(where: { $0.name == setting })?.kind else { return nil }
        return r
    }

    /// `krm patch 'source -> target'`: carry a source's value to a node setting (or out as
    /// OSC, or to a virtual macro) every frame.
    func patch(_ expression: String, range: String?, curve: Double?, smooth: Double?, invert: Bool,
               spring: Double? = nil, quantize: Int? = nil, hold: Double? = nil) throws -> JSONValue {
        let names = allPanes.compactMap { graph.snapshot.nodes[$0]?.name }
        let parts: (source: String, target: String), source: String, target: String
        do {
            parts = try Bus.split(expression)
            source = try resolveBusAddressWithSignals(parts.source)
            target = try Bus.address(parts.target, nodes: names, audio: firstAudioName, midi: defaultMIDIDevice, gamepad: defaultGamepadDevice)
        } catch { throw CommandError("\(error)") }
        if target.hasPrefix("/osc/") || source.hasPrefix("/osc/") {
            guard osc != nil else { throw CommandError(oscStatus) }
        }
        let targetIsMacro = Bus.macroName(target) != nil
        if !target.hasPrefix("/osc/") && !targetIsMacro {
            guard let (name, setting) = Bus.nodeParts(target), let id = graph.snapshot.node(named: name)?.id else {
                throw CommandError("the target must be a node setting, like ripple.fs.strength, a macro like macro.intensity, or OSC out, like osc.td.fader1")
            }
            guard let resolved = resolveParam(id, setting) else {
                let valid = paramSpecs(id).flatMap { $0.kind == .color ? [$0.name, "\($0.name).r", "\($0.name).g", "\($0.name).b", "\($0.name).a"] : [$0.name] }
                throw CommandError("\(name) has no setting '\(setting)'. It has: \(valid.joined(separator: ", "))")
            }
            if case .text = resolved.spec.kind {
                throw CommandError("\(setting) is text; patches drive numbers, colours, switches and choices")
            }
        }
        if let sourceMacro = Bus.macroName(source), macros[sourceMacro] == nil { macros[sourceMacro] = 0 }
        if let targetMacro = Bus.macroName(target), macros[targetMacro] == nil { macros[targetMacro] = 0 }
        // A MIDI/gamepad control has no value until it first moves, nor an OSC address until it
        // first arrives: patching them before is fine.
        guard busValue(source) != nil || source.hasPrefix("/osc/") || source.hasPrefix("/gamepad/")
                || source.hasPrefix("/sig/") || source.hasPrefix("/vision/") || source.hasPrefix("/web/")
                || (source.hasPrefix("/midi/") && midi?.devices.contains(Bus.midiDevice(source) ?? "") == true) else {
            throw CommandError("nothing at \(source) to read. Sources: a node setting (stripes.fs.count), audio.rms/sub/bass/mid/high, midi.cc1, gamepad.lx, macro.intensity, osc.td.fader1, lfo.sine, clock.beat")
        }
        guard source != target else { throw CommandError("a setting cannot drive itself") }
        var sweep: ClosedRange<Double>?
        if let range {
            let ends = range.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }.filter(\.isFinite)
            guard ends.count == 2, ends[0] != ends[1] else { throw CommandError("--range needs two different numbers, like --range 0 180") }
            if ends[0] > ends[1] { throw CommandError("--range goes from low to high; use --invert to turn it around") }
            guard (ends[1] - ends[0]).isFinite else { throw CommandError("--range span is too wide (hi - lo overflows)") }
            sweep = ClosedRange.finiteOrdered(ends[0], ends[1])
        }
        if let smooth, smooth < 0 { throw CommandError("--smooth is seconds, 0 or more") }
        if let curve, curve <= 0 { throw CommandError("--curve must be above 0 (1 is straight)") }
        if let spring, spring < 0 { throw CommandError("--spring must be 0 or more") }
        if let quantize, quantize != 0 && quantize < 2 { throw CommandError("--quantize must be 0 (off) or 2 or more steps") }
        if let hold, hold < 0 { throw CommandError("--hold is seconds, 0 or more") }
        let new = Patch(source: source, target: target, range: sweep, curve: curve ?? 1, smooth: smooth ?? 0, invert: invert,
                        spring: spring ?? 0, quantize: quantize ?? 0, hold: hold ?? 0)
        patches.add(new)
        patchbayState.logCommand("krm patch '\(new.source) -> \(new.target)'")
        needsPresent = true
        return .string(new.summary)
    }

    /// Normalize a macro name from `"intensity"`, `"macro.intensity"`, or `"/macro/intensity"`.
    func normalizeMacroName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let candidate: String
        if trimmed.hasPrefix("/macro/") {
            candidate = String(trimmed.dropFirst("/macro/".count))
        } else if trimmed.hasPrefix("macro.") {
            candidate = String(trimmed.dropFirst("macro.".count))
        } else {
            candidate = trimmed
        }
        guard !candidate.isEmpty, !candidate.contains(" "), !candidate.contains("/") else {
            throw CommandError("'\(raw)' is not a valid macro name (no spaces or slashes)")
        }
        return candidate
    }

    /// `krm macro`: list, read, set (`0...1`), or delete virtual bus macros.
    func setMacro(_ name: String?, _ value: Double?, delete: Bool = false) throws -> JSONValue {
        if delete {
            let macro = try normalizeMacroName(name ?? "")
            patches.removeMacro(macro)
            macros.removeValue(forKey: macro)
            needsPresent = true
            return .string("removed macro '\(macro)'")
        }
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .object(Dictionary(uniqueKeysWithValues: macros.sorted(by: { $0.key < $1.key }).map { ($0.key, .number($0.value)) }))
        }
        let macro = try normalizeMacroName(name)
        if let value {
            let clamped = min(max(value, 0), 1)
            macros[macro] = clamped
            let addr = "/macro/\(macro)"
            if timeline.tracks.contains(where: { $0.address == addr }) {
                timelineManualOverrides.insert(addr)
            }
            if timeline.isRecording {
                if timeline.recordSample(address: addr, name: "macro.\(macro)", value: clamped, minValue: 0, maxValue: 1) {
                    timelineManualOverrides.insert(addr)
                }
            }
            needsPresent = true
            return .number(clamped)
        }
        guard let current = macros[macro] else {
            throw CommandError("no macro '\(macro)'; set it with 'krm macro \(macro) 0.5'")
        }
        return .number(current)
    }

    /// `krm gamepad`: list connected gamepads and moved controls, or set/read a control (`0...1`).
    func injectGamepad(device: String?, control: String?, value: Double?) throws -> JSONValue {
        guard let control, !control.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .object(["devices": .array(gamepad.devices.map { .string($0) }),
                            "moved": .array(gamepad.moved.map { .string($0) })])
        }
        guard Signals.gamepadControl(control) else {
            throw CommandError("unknown gamepad control '\(control)'. Available: \(Signals.gamepadControls.joined(separator: ", "))")
        }
        let rawDev = (device ?? defaultGamepadDevice ?? "pad1").trimmingCharacters(in: .whitespaces)
        let clean = Signals.midiName(rawDev)
        let dev = clean.isEmpty ? "pad1" : clean
        let addr = "/gamepad/\(dev)/\(control)"
        if let value {
            let clamped = min(max(value, 0), 1)
            gamepad.inject(device: dev, control: control, value: clamped)
            needsPresent = true
            return .object(["address": .string(addr), "value": .number(clamped)])
        }
        return gamepad.value(addr).map { .number($0) } ?? .null
    }

    /// The selected pane's patches as the inspector edits them, and the sounds/sources it offers.
    func inspectorDrives() -> (drives: [String: InspectorModel.Drive], sources: [InspectorModel.Source], sends: [String: String]) {
        let bands = [("rms", "level"), ("sub", "sub"), ("bass", "bass"), ("mid", "mid"), ("high", "high")]
        var sources = allPanes.filter { panes[$0] is AudioNode }.compactMap { graph.snapshot.nodes[$0]?.name }
            .flatMap { name in bands.map { InspectorModel.Source(address: "/audio/\(name)/\($0.0)", label: "\(name) · \($0.1)") } }
        // Patchbay Signal / Time / Vision nodes first so any node you drop on canvas is front-and-center in MOD
        // and draws a live dashed MOD wire from that node in the Patchbay.
        let paneSet = Set(allPanes)
        let extraNodeIDs = graph.snapshot.nodes.values
            .filter { !paneSet.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map(\.id)
        let orderedNodeIDs = allPanes + extraNodeIDs
        var seenAddresses: Set<String> = Set(sources.map(\.address))
        for sid in orderedNodeIDs {
            guard let rec = graph.snapshot.nodes[sid] else { continue }
            if SignalNodeEngine.signalNodeKinds.contains(rec.kind) || rec.kind == "noise" || rec.kind == "ramp" {
                let addr = "/sig/\(rec.name)/out"
                if seenAddresses.insert(addr).inserted {
                    sources.append(InspectorModel.Source(address: addr, label: "Node · \(rec.name) (\(rec.kind))"))
                }
            } else if rec.kind == "vision" {
                for field in ["x", "y", "mag"] {
                    let addr = "/vision/track/\(rec.name)/\(field)"
                    if seenAddresses.insert(addr).inserted {
                        sources.append(InspectorModel.Source(address: addr, label: "Vision · \(rec.name) \(field)"))
                    }
                }
            }
        }
        // MIDI and gamepad controls that have moved, most recent first, then OSC, Macros, Master Clock, LFOs.
        sources += (midi?.moved ?? []).map { address in
            InspectorModel.Source(address: address, label: "MIDI · " + address.dropFirst("/midi/".count).replacingOccurrences(of: "/", with: " "))
        }
        sources += gamepad.moved.map { address in
            InspectorModel.Source(address: address, label: "Gamepad · " + address.dropFirst("/gamepad/".count).replacingOccurrences(of: "/", with: " "))
        }
        sources += (osc?.moved ?? []).map { InspectorModel.Source(address: $0, label: "OSC · " + $0.dropFirst("/osc".count)) }
        let macroNames = macros.keys.sorted()
        if macroNames.isEmpty {
            sources.append(InspectorModel.Source(address: "/macro/macro1", label: "Macro · macro1"))
        } else {
            sources += macroNames.map { InspectorModel.Source(address: "/macro/\($0)", label: "Macro · \($0)") }
        }
        sources += [InspectorModel.Source(address: "/time/master/seconds", label: "Master Clock · seconds"),
                    InspectorModel.Source(address: "/time/master/beats", label: "Master Clock · beats"),
                    InspectorModel.Source(address: "/time/clock/beat", label: "Master Clock · beat"),
                    InspectorModel.Source(address: "/time/clock/bar", label: "Master Clock · bar"),
                    InspectorModel.Source(address: "/clock/bpm", label: "External Clock · BPM"),
                    InspectorModel.Source(address: "/clock/phase", label: "External Clock · beat phase"),
                    InspectorModel.Source(address: "/clock/bar_phase", label: "External Clock · bar phase"),
                    InspectorModel.Source(address: "/clock/timecode", label: "External Clock · timecode (s)"),
                    InspectorModel.Source(address: "/clock/locked", label: "External Clock · locked")]
        sources += Signals.lfoShapes.map { InspectorModel.Source(address: "/lfo/\($0)/1", label: "LFO · \($0)") }
        guard let id = focused else { return ([:], sources, [:]) }
        let (drives, sends) = drivesAndSends(of: id)
        return (drives, sources, sends)
    }

    /// A pane's settings driven by patches, and those it sends out as OSC, by setting name.
    func drivesAndSends(of id: NodeID) -> (drives: [String: InspectorModel.Drive], sends: [String: String]) {
        guard let name = graph.snapshot.nodes[id]?.name else { return ([:], [:]) }
        var drives: [String: InspectorModel.Drive] = [:], sends: [String: String] = [:]
        for p in patches.patches {
            if p.target.hasPrefix("/osc/") {
                if let (node, setting) = Bus.nodeParts(p.source), node == name { sends[setting] = String(p.target.dropFirst("/osc".count)) }
                continue
            }
            guard let (node, setting) = Bus.nodeParts(p.target), node == name,
                  let resolved = resolveParam(id, setting) else { continue }
            let full: ClosedRange<Double> = {
                if resolved.channel == nil, case .number(let r) = resolved.spec.kind { return r }
                return 0...1
            }()
            let range = p.range ?? full
            drives[setting] = InspectorModel.Drive(source: p.source, low: range.lowerBound, high: range.upperBound,
                                                   curve: p.curve, smooth: p.smooth, invert: p.invert,
                                                   spring: p.spring, quantize: p.quantize, hold: p.hold)
        }
        return (drives, sends)
    }

    // MARK: Agents look at their work (KRAMA_SPEC.md Phase 4 item 2)

    /// `krm inspect [node]`: everything the inspector shows for a pane (or the whole graph
    /// when `name` is omitted), as data: its settings with what each may be, inputs, drives,
    /// OSC sends, shader error, snapshots, and where it is.
    func inspect(_ name: String? = nil) throws -> JSONValue {
        guard let name, !name.isEmpty else {
            return .object([
                "selected": nameJSON(focused),
                "nodes": .array(try allPanes.compactMap { id in
                    guard let n = graph.snapshot.nodes[id]?.name else { return nil }
                    return try inspect(n)
                }),
            ])
        }
        let id = try node(named: name)
        guard case .object(var result) = try settings(of: name), let record = graph.snapshot.nodes[id] else {
            throw CommandError("no node named \(name)")
        }
        let (drives, sends) = drivesAndSends(of: id)
        result["drives"] = .object(drives.mapValues { d in
            .object(["source": .string(d.source), "low": .number(d.low), "high": .number(d.high),
                     "curve": .number(d.curve), "smooth": .number(d.smooth), "invert": .bool(d.invert),
                     "spring": .number(d.spring), "quantize": .number(Double(d.quantize)), "hold": .number(d.hold)])
        })
        result["osc_sends"] = .object(sends.mapValues { .string($0) })
        if let shader = panes[id] as? ShaderNode { result["error"] = shader.errorText.map { .string($0) } ?? .null }
        if let audio = panes[id] as? AudioNode {
            result["loading"] = .bool(audio.isLoading)
            result["error"] = audio.decodeError.map { .string($0) } ?? .null
        }
        if case .string(let file)? = record.params["file"] { result["file"] = .string(file) }
        result["selected"] = .bool(id == focused)
        result["minimized"] = .bool(minimized.contains(id))
        result["snapshots"] = .array(history.entries(for: record.name).map { e in
            .object(["number": .number(Double(e.number)), "time": .string(HistoryFormat.time(e.date)),
                     "name": e.name.map { .string($0) } ?? .null, "reason": .string(e.reason)])
        })
        return .object(result)
    }

    /// `krm screenshot`: the canvas as it looks now (drawn off-screen, so also while the window
    /// is hidden or covered), or one pane's own picture, as PNG. With `out` the file is written
    /// there; without, the PNG comes back (base64) for krm to save or an agent to look at.
    func screenshot(_ name: String?, out: String?, maxSide: Int) throws -> JSONValue {
        let texture: MTLTexture
        if let name {
            let id = try node(named: name)
            guard let pane = panes[id] else { throw CommandError("\(name) is not open") }
            if let r3d = pane as? Render3DNode, r3d.isWaitingForIBL {
                r3d.prewarmEnvironment()
                let deadline = Date().addingTimeInterval(0.75)
                while r3d.isWaitingForIBL, Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
                }
            }
            guard let commandBuffer = context.queue.makeCommandBuffer() else { throw CommandError("could not draw the node") }
            renderNodes(commandBuffer)
            if pane.needsRender {
                pane.render(commandBuffer)
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            guard let picture = pane.outputTexture else { throw CommandError("\(name) has no picture of its own (a code pane): take the canvas") }
            texture = picture
        } else {
            let size = metalLayer.drawableSize
            let canvas = try context.makeTarget(width: Int(size.width), height: Int(size.height))
            guard let commandBuffer = context.queue.makeCommandBuffer() else { throw CommandError("could not draw the canvas") }
            renderNodes(commandBuffer)
            compositor.draw(placements(canvasWidth: canvas.width, canvasHeight: canvas.height), into: canvas, clear: clear, commandBuffer: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            texture = canvas
        }
        let png: Data
        do { png = try pngData(texture, maxSide: maxSide) } catch { throw CommandError("\(error)") }
        let shown = name ?? "canvas"
        if let out {
            let expandedOut = (out as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expandedOut) {
                throw CommandError("\(expandedOut) already exists")
            }
            do { try png.write(to: URL(fileURLWithPath: expandedOut)) } catch { throw CommandError("could not write \(out): \(error.localizedDescription)") }
            return .object(["of": .string(shown), "file": .string(expandedOut)])
        }
        return .object(["of": .string(shown), "png": .string(png.base64EncodedString())])
    }

    // MARK: Learn (KRAMA_SPEC.md Phase 3 step 6)

    /// Waiting for a MIDI control or OSC value to move, to drive `learner.target`.

    var sourceChanges: [String: Date] {
        (midi?.changes ?? [:])
            .merging(osc?.changes ?? [:]) { a, b in max(a, b) }
            .merging(gamepad.changes) { a, b in max(a, b) }
    }

    /// `krm learn <setting>`: the next MIDI control moved, gamepad control moved, or OSC value changed
    /// drives the setting (`nil` stops waiting). Returns what to do next.
    func learn(_ text: String?) throws -> String {
        learnTimer?.invalidate(); learnTimer = nil
        guard let text else {
            defer { learner = nil }
            return learner == nil ? "nothing was learning" : "stopped learning"
        }
        let names = allPanes.compactMap { graph.snapshot.nodes[$0]?.name }
        let target: String
        do { target = try Bus.address(text, nodes: names, audio: firstAudioName, midi: defaultMIDIDevice, gamepad: defaultGamepadDevice) } catch { throw CommandError("\(error)") }
        guard let (name, setting) = Bus.nodeParts(target), let id = graph.snapshot.node(named: name)?.id,
              resolveParam(id, setting) != nil else {
            throw CommandError("'\(text)' is not a setting of an open node, like ripple.fs.strength")
        }
        guard midi != nil || osc != nil || !gamepad.devices.isEmpty else {
            throw CommandError("nothing to learn from: MIDI did not start, no gamepad connected, and \(oscStatus)")
        }
        let learning = Learner(target: target, changes: sourceChanges)
        learner = learning
        learnTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let learner = self.learner, let source = learner.pick(self.sourceChanges) else { return }
                self.learnTimer?.invalidate(); self.learnTimer = nil; self.learner = nil
                _ = try? self.patch("\(source) -> \(learner.target)", range: nil, curve: nil, smooth: nil, invert: false)
            }
        }
        return "learning \(name).\(setting): move a MIDI or gamepad control or change an OSC value. 'krm learn --cancel' stops."
    }

    /// The selected pane's setting being learned, for the inspector.
    var learningSetting: String? {
        guard let learner, let id = focused, let name = graph.snapshot.nodes[id]?.name,
              let (node, setting) = Bus.nodeParts(learner.target), node == name else { return nil }
        return setting
    }

    /// The inspector sends a setting of the selected pane out as OSC at `path` ("" stops
    /// it), through the same path as `krm patch` and `krm unpatch`.
    func setOSCSend(_ setting: String, _ path: String) throws {
        guard let id = focused, let name = graph.snapshot.nodes[id]?.name else { return }
        let source = Bus.nodeAddress(name, setting), path = path.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty, path.count < 2 || !path.hasPrefix("/") || path.contains(" ") {
            throw CommandError("an OSC address starts with / and has no spaces, like /krama/angle")
        }
        for p in patches.patches where p.source == source && p.target.hasPrefix("/osc/") { try? unpatch(p.target) }
        guard !path.isEmpty else { return }
        _ = try patch("\(source) -> /osc\(path)", range: nil, curve: nil, smooth: nil, invert: false)
    }

    /// The inspector drives a setting of the selected pane (nil stops it), through the same
    /// path as `krm patch` and `krm unpatch`.
    func setDrive(_ setting: String, _ drive: InspectorModel.Drive?) throws {
        guard let id = focused, let name = graph.snapshot.nodes[id]?.name else { return }
        let target = Bus.nodeAddress(name, setting)
        guard let drive else { try? unpatch(target); return }
        let hasRange = resolveParam(id, setting).map {
            if $0.channel != nil { return true }
            if case .number = $0.spec.kind { return true }
            if case .color = $0.spec.kind { return true }
            return false
        } ?? false
        _ = try patch("\(drive.source) -> \(target)", range: hasRange ? "\(drive.low) \(drive.high)" : nil,
                      curve: drive.curve, smooth: drive.smooth, invert: drive.invert,
                      spring: drive.spring, quantize: drive.quantize, hold: drive.hold)
    }

    /// `krm unpatch <target>`: stop driving a setting. A drawing setting shows its own value
    /// again; a node's own setting keeps the last value the patch gave it.
    func unpatch(_ text: String) throws {
        let names = allPanes.compactMap { graph.snapshot.nodes[$0]?.name }
        let target: String
        do { target = try Bus.address(text, nodes: names, audio: firstAudioName, midi: defaultMIDIDevice, gamepad: defaultGamepadDevice) } catch { throw CommandError("\(error)") }
        guard patches.remove(target: target) else { throw CommandError("nothing drives \(target). Run 'krm patches' to see the patches.") }
        oscSent[target] = nil
        if let (name, setting) = Bus.nodeParts(target), let id = graph.snapshot.node(named: name)?.id {
            patched[id]?[setting] = nil
            if let resolved = resolveParam(id, setting), resolved.channel != nil {
                let baseName = resolved.spec.name
                let stillDriven = patches.patches.contains { p in
                    guard let (n, s) = Bus.nodeParts(p.target), n == name else { return false }
                    return s == baseName || s == "\(baseName).r" || s == "\(baseName).g" || s == "\(baseName).b"
                }
                if !stillDriven { patched[id]?[baseName] = nil }
            }
        }
        patchbayState.logCommand("krm unpatch \(target)")
        needsPresent = true
    }

    // MARK: History (KRAMA_SPEC.md section 6.7)


    /// Record a snapshot of a node's settings (and a shader's source). Nil when nothing
    /// changed since its last one.
    @discardableResult
    func takeSnapshot(_ id: NodeID, reason: String, name: String? = nil) -> History.Entry? {
        guard let nodeName = graph.snapshot.nodes[id]?.name else { return nil }
        var values: [String: ParamValue] = [:]
        for spec in paramSpecs(id) { values[spec.name] = paramValue(id, spec.name) }
        let entry = history.record(node: nodeName, reason: reason, values: values, source: (panes[id] as? ShaderNode)?.goodSource, name: name)
        if let entry, let picture = thumbnail(id) { snapshotPictures[entry.number] = picture }
        if let entry { emit("snapshot_saved", ["node": .string(nodeName), "number": .number(Double(entry.number)), "name": entry.name.map { .string($0) } ?? .null]) }
        return entry
    }

    /// Delete a snapshot and its picture (History's delete button, `krm history --delete`).
    func deleteSnapshot(_ number: Int) throws {
        guard history.remove(number) else { throw CommandError("no snapshot \(number); krm history lists them") }
        snapshotPictures[number] = nil
    }

    /// Small pictures of panes as they looked when each snapshot was taken, by snapshot number
    /// (KRAMA_SPEC.md Phase 3b step 5). Kept while Krama runs.

    /// A pane's current picture, at most 160 points wide: a CPU read of its texture, done only
    /// when a snapshot is taken or pass thumbnails refresh, never per frame.
    func thumbnail(_ id: NodeID) -> NSImage? {
        guard let texture = panes[id]?.outputTexture else { return nil }
        return textureThumbnail(texture, maxWidth: 160)
    }

    func textureThumbnail(_ texture: MTLTexture, maxWidth: CGFloat = 160) -> NSImage? {
        textureThumbnailImage(texture, maxWidth: maxWidth)
    }

    func inspectorPasses() -> [InspectorModel.PassPreview] {
        guard let id = focused, let shader = panes[id] as? ShaderNode else { return [] }
        return shader.passTargets.compactMap { target in
            guard let tex = shader.passTexture(target) else { return nil }
            return InspectorModel.PassPreview(name: target, width: tex.width, height: tex.height,
                                              picture: textureThumbnail(tex, maxWidth: 120))
        }
    }

    func focusedPassTargets() -> [String] {
        (focused.flatMap { panes[$0] as? ShaderNode })?.passTargets ?? []
    }

    func selectFocusedPass(_ target: String?) {
        guard let id = focused, let shader = panes[id] as? ShaderNode else { return }
        shader.selectedPass = target
        needsPresent = true
    }


    /// `krm history --go`: put a snapshot's settings back on its node. A shader's file is
    /// not changed (source files are never written), so only its settings come back.
    func restore(_ number: Int) throws -> String {
        guard let entry = history.entry(number) else {
            throw CommandError("no snapshot \(number); krm history lists them")
        }
        guard let id = graph.snapshot.node(named: entry.node)?.id else {
            throw CommandError("snapshot \(number) is of \(entry.node), which is no longer open")
        }
        let specs = paramSpecs(id)
        settingsUndo.beginGroup(); defer { settingsUndo.endGroup() }  // one Cmd+Z takes it all back
        for (name, value) in entry.values.sorted(by: { $0.key < $1.key }) where specs.contains(where: { $0.name == name }) {
            if paramValue(id, name) != value { try? apply(value, to: name, of: id) }
        }
        let codeChanged = entry.source != nil && entry.source != (panes[id] as? ShaderNode)?.goodSource
        emit("snapshot_restored", ["node": .string(entry.node), "number": .number(Double(number))])
        return "\(entry.node): settings of snapshot \(number) put back" + (codeChanged ? "; the shader's code has changed since, and stays as it is" : "")
    }

}
