import Foundation
import KramaCommands
import KramaCore
import KramaRender
import QuartzCore

extension AppDelegate {
    /// Live performance Show Deck, Cue Stack, Control Surface, Themes, Show Mode, and Projection Mapping commands.
    func registerShowAndStageCommands(_ view: CanvasView) {
        registry.register(CommandSpec("deck", "Control the Show Deck clip grid, quantized launch, autopilot, beat-sync, and Preview/Program bus",
                                      params: [CommandParam("action", .string, required: true, "state, launch, column, clear, take, blind, crossfade, assign, blend, opacity, quantize, autopilot, beatsync"),
                                               CommandParam("layer", .number, required: false, "1-based layer number"),
                                               CommandParam("column", .number, required: false, "1-based column number"),
                                               CommandParam("value", .string, required: false, "path/node name, blend mode, quantize/autopilot mode, opacity, or on/off"),
                                               CommandParam("beats", .number, required: false, "target beats for beat-sync / autopilot")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "state").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let layer = Int(clampingRounded: args["layer"]?.numberValue ?? 1, to: 1...1000) - 1
            let col = Int(clampingRounded: args["column"]?.numberValue ?? 1, to: 1...1000) - 1
            let value = args["value"]?.stringValue ?? ""
            defer { self?.refreshDeck(); self?.refreshStudio() }
            switch action {
            case "state":
                return .object([
                    "layers": .number(Double(view.showDeck.layers.count)),
                    "columns": .number(Double(view.showDeck.columns)),
                    "blind_preview": .bool(view.showDeck.blindPreview),
                    "crossfader": .number(view.showDeck.crossfader),
                    "beat": .number((view.deckCurrentBeat() * 100).rounded() / 100),
                ])
            case "launch":
                try view.deckLaunch(layer: layer, column: col, immediate: value.lowercased() == "immediate")
                return .string("launched L\(layer + 1):C\(col + 1)")
            case "column":
                try view.deckLaunchColumn(col, immediate: value.lowercased() == "immediate")
                return .string("launched column \(col + 1)")
            case "clear":
                view.deckClearLayer(layer)
                return .string("cleared layer \(layer + 1)")
            case "take":
                view.deckTakePreview()
                return .string("committed Preview to Program")
            case "blind":
                let on = value.isEmpty ? !view.showDeck.blindPreview : (value.lowercased() == "true" || value.lowercased() == "on" || value == "1")
                view.showDeck.blindPreview = on
                view.needsPresent = true
                return .bool(on)
            case "crossfade":
                let xf = (Double(value) ?? 0).clampedFinite(to: 0...1)
                view.showDeck.crossfader = xf
                view.needsPresent = true
                return .number(xf)
            case "assign":
                if (try? view.node(named: value)) != nil {
                    try view.deckAssignPane(layer: layer, column: col, nodeName: value)
                } else {
                    try view.deckAssignFile(layer: layer, column: col, path: value)
                }
                return .string("assigned \(value) to L\(layer + 1):C\(col + 1)")
            case "blend":
                guard view.showDeck.layers.indices.contains(layer), let mode = KramaCore.BlendMode.from(label: value) else {
                    throw CommandError("invalid layer or blend mode '\(value)'")
                }
                view.showDeck.layers[layer].blendMode = mode
                view.needsPresent = true
                return .string(mode.label)
            case "opacity":
                guard view.showDeck.layers.indices.contains(layer), let op = Double(value), op.isFinite else {
                    throw CommandError("invalid layer or opacity '\(value)'")
                }
                view.showDeck.layers[layer].opacity = op.clampedFinite(to: 0...1)
                view.needsPresent = true
                return .number(view.showDeck.layers[layer].opacity)
            case "quantize":
                guard var clip = view.showDeck.clip(layer: layer, column: col), let q = LaunchQuantization.from(name: value) else {
                    throw CommandError("invalid slot or quantize '\(value)'")
                }
                clip.quantize = q
                view.deckUpdateClip(layer: layer, column: col, clip: clip)
                return .string(q.label)
            case "autopilot":
                guard var clip = view.showDeck.clip(layer: layer, column: col), let a = ClipAutopilot.from(name: value) else {
                    throw CommandError("invalid slot or autopilot '\(value)'")
                }
                clip.autopilot = a
                view.deckUpdateClip(layer: layer, column: col, clip: clip)
                return .string(a.label)
            case "beatsync":
                guard var clip = view.showDeck.clip(layer: layer, column: col) else {
                    throw CommandError("empty deck slot L\(layer + 1):C\(col + 1)")
                }
                clip.beatSync = value.isEmpty ? !clip.beatSync : (value.lowercased() == "true" || value.lowercased() == "on" || value == "1")
                if let b = args["beats"]?.numberValue { clip.targetBeats = max(0.25, b) }
                view.deckUpdateClip(layer: layer, column: col, clip: clip)
                return .bool(clip.beatSync)
            default:
                throw CommandError("unknown deck action '\(action)'")
            }
        }
        registry.register(CommandSpec("cue", "Control the Phase 6.3 Cue Stack: go, next, prev, capture, list, trigger, autofollow, delete, node",
                                      params: [CommandParam("action", .string, required: true, "go, next, prev, capture, list, trigger, autofollow, delete, or node"),
                                               CommandParam("target", .string, required: false, "cue number/name (or cue name when capturing)"),
                                               CommandParam("fade", .number, required: false, "crossfade duration in seconds"),
                                               CommandParam("column", .number, required: false, "1-based Show Deck column to launch"),
                                               CommandParam("source", .string, required: false, "Bus address for conditional trigger (e.g. audio.bass, osc.go)"),
                                               CommandParam("op", .string, required: false, "trigger operator: crossUp, crossDown, >, <, >=, <="),
                                               CommandParam("threshold", .number, required: false, "trigger threshold (0..1)")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let target = args["target"]?.stringValue ?? ""
            let fade = args["fade"]?.numberValue
            let deckCol = args["column"]?.numberValue.map { max(0, Int(clampingRounded: $0, to: 1...1000) - 1) }
            defer { self?.refreshDeck(); self?.refreshInspector(); self?.refreshStudio() }
            switch action {
            case "capture":
                let cue = view.captureCue(name: target.isEmpty ? nil : target, fade: fade ?? 1.0, deckColumn: deckCol)
                return .object(["number": .number(Double(cue.number)), "name": .string(cue.name), "fade": .number(cue.fadeSeconds), "params": .number(Double(cue.targets.count))])
            case "go":
                let q = target.isEmpty ? "1" : target
                let cue = try view.cueGo(query: q, fade: fade)
                return .object(["fired": .number(Double(cue.number)), "name": .string(cue.name), "fade": .number(fade ?? cue.fadeSeconds)])
            case "next":
                guard let cue = view.cueNext() else { throw CommandError("no cues recorded; run 'krm cue capture' first") }
                return .object(["fired": .number(Double(cue.number)), "name": .string(cue.name), "fade": .number(cue.fadeSeconds)])
            case "prev", "previous":
                guard let cue = view.cuePrevious() else { throw CommandError("no cues recorded; run 'krm cue capture' first") }
                return .object(["fired": .number(Double(cue.number)), "name": .string(cue.name), "fade": .number(cue.fadeSeconds)])
            case "list":
                return .array(view.cueStack.cues.enumerated().map { idx, c in
                    .object([
                        "number": .number(Double(c.number)),
                        "name": .string(c.name),
                        "fade": .number(c.fadeSeconds),
                        "active": .bool(view.cueStack.currentIndex == idx),
                        "params": .number(Double(c.targets.count)),
                    ])
                })
            case "trigger":
                guard let num = Int(target), let idx = view.cueStack.cues.firstIndex(where: { $0.number == num }) else {
                    throw CommandError("no cue #\(target)")
                }
                let srcText = args["source"]?.stringValue ?? ""
                if srcText.isEmpty || srcText.lowercased() == "off" {
                    view.cueStack.cues[idx].followTrigger = nil
                    return .string("cleared trigger on cue #\(num)")
                }
                let names = view.paneRows().map(\.name)
                let firstAudio = view.paneRows().first(where: { $0.kind == "audio" })?.name
                let resolved: String
                do { resolved = try Bus.address(srcText, nodes: names, audio: firstAudio) } catch { throw CommandError("\(error)") }
                let rawOp = args["op"]?.stringValue ?? "crossUp"
                guard let op = CueFollowOp.from(name: rawOp) else {
                    throw CommandError("unknown trigger op '\(rawOp)' (use crossUp, crossDown, above/>, below/<, >=, <=)")
                }
                let threshold = args["threshold"]?.numberValue ?? 0.5
                view.cueStack.cues[idx].followTrigger = CueFollowTrigger(address: resolved, op: op, threshold: threshold)
                return .string("cue #\(num) follow -> \(resolved) \(op.label) \(threshold)")
            case "autofollow":
                guard let num = Int(target), let idx = view.cueStack.cues.firstIndex(where: { $0.number == num }) else {
                    throw CommandError("no cue #\(target)")
                }
                let delay = args["fade"]?.numberValue ?? args["threshold"]?.numberValue
                view.cueStack.cues[idx].autoFollowSeconds = delay.map { max(0, $0) }
                return delay.map { .number($0) } ?? .string("cleared auto-follow on cue #\(num)")
            case "delete":
                guard let num = Int(target), let idx = view.cueStack.cues.firstIndex(where: { $0.number == num }) else {
                    throw CommandError("no cue #\(target)")
                }
                view.cueStack.removeCue(at: idx)
                return .string("deleted cue #\(num)")
            case "node":
                return .string(try view.openCueNode(targetName: target.isEmpty ? nil : target))
            default:
                throw CommandError("unknown cue action '\(action)'")
            }
        }
        registry.register(CommandSpec("timeline", "Control the Phase 11.1/11.6 Timeline (Bezier keyframe tracks, Bus trigger wait gates, and live gesture recording): status, play, pause, stop, start, end, seek, record, record-mode, arm, simplify, undo-take, loop, speed, duration, add-track, remove-track, keyframe, trigger, remove-trigger, continue, node, open, clear",
                                      params: [CommandParam("action", .string, required: false, "status, play, pause, stop, start, end, seek, record, record-mode, arm, simplify, undo-take, loop, speed, duration, add-track, remove-track, keyframe, trigger, remove-trigger, continue, node, open, or clear"),
                                               CommandParam("target", .string, required: false, "track name/address, trigger name, or node name"),
                                               CommandParam("time", .number, required: false, "time in seconds (seek, keyframe, trigger, duration)"),
                                               CommandParam("value", .number, required: false, "keyframe value, speed, or trigger threshold"),
                                               CommandParam("curve", .string, required: false, "keyframe interpolation: bezier, linear, ease, hold"),
                                               CommandParam("op", .string, required: false, "trigger operator: crossUp, crossDown, >, <, >=, <="),
                                               CommandParam("address", .string, required: false, "Bus address for track or trigger condition"),
                                               CommandParam("min", .number, required: false, "track min value (default 0)"),
                                               CommandParam("max", .number, required: false, "track max value (default 1)"),
                                               CommandParam("jump", .number, required: false, "optional jump target seconds for conditional jump trigger"),
                                               CommandParam("timeout", .number, required: false, "optional timeout seconds for wait trigger")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let target = args["target"]?.stringValue ?? ""
            let timeArg = args["time"]?.numberValue
            let valArg = args["value"]?.numberValue
            defer {
                view.syncTimelineNodes()
                self?.refreshDeck()
                self?.refreshInspector()
                self?.refreshStudio()
            }
            let resolveAddr: (String) -> String = { raw in
                (try? Bus.address(
                    raw,
                    nodes: Array(view.graph.snapshot.nodes.values.map(\.name)),
                    audio: view.firstAudioName,
                    midi: view.defaultMIDIDevice,
                    gamepad: view.defaultGamepadDevice
                )) ?? raw
            }
            switch action {
            case "status", "list", "":
                return .object([
                    "playing": .bool(view.timeline.isPlaying),
                    "recording": .bool(view.timeline.isRecording),
                    "record_mode": .string(view.timeline.recordMode.rawValue),
                    "recorded_samples": .number(Double(view.timeline.activeTakeSampleCount)),
                    "loop": .bool(view.timeline.loop),
                    "playhead": .number(view.timeline.playhead),
                    "duration": .number(view.timeline.duration),
                    "speed": .number(view.timeline.speed),
                    "waiting_trigger": view.timeline.activeWaitingTrigger.map { .string($0.name) } ?? .null,
                    "tracks": .array(view.timeline.tracks.map { tr in
                        .object([
                            "name": .string(tr.name),
                            "address": .string(tr.address),
                            "keyframes": .number(Double(tr.keyframes.count)),
                            "armed": .bool(view.timeline.armedTracks.contains(tr.id)),
                            "muted": .bool(tr.muted),
                            "solo": .bool(tr.solo),
                            "value": tr.evaluate(at: view.timeline.playhead).map(JSONValue.number) ?? .null,
                        ])
                    }),
                    "triggers": .array(view.timeline.triggers.map { tg in
                        .object([
                            "name": .string(tg.name),
                            "time": .number(tg.time),
                            "address": .string(tg.condition.address),
                            "op": .string(tg.condition.op.rawValue),
                            "threshold": .number(tg.condition.threshold),
                            "action": .string(tg.action.label),
                            "enabled": .bool(tg.enabled),
                        ])
                    }),
                ])
            case "play":
                view.timeline.isPlaying = true
                view.lastTimelineTick = CACurrentMediaTime()
                view.needsPresent = true
                return .object(["playing": .bool(true), "playhead": .number(view.timeline.playhead)])
            case "pause":
                if view.timeline.isRecording { _ = view.setTimelineRecording(false) }
                view.timeline.isPlaying = false
                view.lastTimelineTick = nil
                return .object(["playing": .bool(false), "playhead": .number(view.timeline.playhead)])
            case "record", "rec":
                let wantOn: Bool = target.isEmpty
                    ? !view.timeline.isRecording
                    : (target.lowercased() == "on" || target.lowercased() == "true" || target == "1" || target.lowercased() == "start")
                let tracksSimplified = view.setTimelineRecording(wantOn)
                return .object([
                    "recording": .bool(view.timeline.isRecording),
                    "playing": .bool(view.timeline.isPlaying),
                    "mode": .string(view.timeline.recordMode.rawValue),
                    "tracks_recorded": .number(Double(tracksSimplified)),
                    "samples": .number(Double(view.timeline.activeTakeSampleCount)),
                ])
            case "record-mode":
                guard let mode = TimelineRecordMode.from(name: target) else {
                    throw CommandError("unknown record mode '\(target)' (use overdub or replace)")
                }
                view.timeline.recordMode = mode
                return .string(mode.rawValue)
            case "arm":
                if target.isEmpty || target.lowercased() == "all" || target.lowercased() == "clear" {
                    view.timeline.armedTracks.removeAll()
                    return .string("cleared track arming (auto-record all moved parameters)")
                }
                guard let tr = view.timeline.tracks.first(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame || $0.address == target }) else {
                    throw CommandError("no timeline track matching '\(target)'")
                }
                view.timeline.toggleArm(trackID: tr.id)
                let armed = view.timeline.armedTracks.contains(tr.id)
                return .object(["track": .string(tr.name), "armed": .bool(armed)])
            case "simplify", "smooth":
                let eps = valArg ?? 0.008
                if target.isEmpty {
                    view.simplifyTimelineTracks(trackID: nil, epsilon: eps)
                    return .string("simplified all \(view.timeline.tracks.count) tracks")
                }
                guard let tr = view.timeline.tracks.first(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame || $0.address == target }) else {
                    throw CommandError("no timeline track matching '\(target)'")
                }
                view.simplifyTimelineTracks(trackID: tr.id, epsilon: eps)
                let count = view.timeline.tracks.first(where: { $0.id == tr.id })?.keyframes.count ?? 0
                return .object(["track": .string(tr.name), "keyframes": .number(Double(count))])
            case "undo-take":
                let ok = view.undoTimelineRecordingTake()
                return .bool(ok)
            case "stop":
                view.timeline.stop()
                view.lastTimelineTick = nil
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.needsPresent = true
                return .object(["playing": .bool(false), "playhead": .number(view.timeline.playhead)])
            case "start", "jump-start":
                view.timeline.jumpToStart()
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.needsPresent = true
                return .number(view.timeline.playhead)
            case "end", "jump-end":
                view.timeline.jumpToEnd()
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.needsPresent = true
                return .number(view.timeline.playhead)
            case "seek":
                let sec: Double
                if target.lowercased() == "start" {
                    sec = 0
                } else if target.lowercased() == "end" {
                    sec = view.timeline.duration
                } else {
                    sec = timeArg ?? Double(target) ?? 0
                }
                view.timeline.seek(to: sec)
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                view.needsPresent = true
                return .number(view.timeline.playhead)
            case "loop":
                let on: Bool = target.isEmpty ? !view.timeline.loop : (target.lowercased() == "true" || target.lowercased() == "on" || target == "1")
                view.timeline.loop = on
                return .bool(on)
            case "speed":
                let spd = valArg ?? Double(target) ?? 1.0
                view.timeline.speed = min(max(spd.finiteOr(1.0), 0.05), 8.0)
                return .number(view.timeline.speed)
            case "duration":
                let dur = timeArg ?? valArg ?? Double(target) ?? 32.0
                view.timeline.duration = max(1.0, dur.finiteOr(32.0))
                view.timeline.playhead = min(view.timeline.playhead, view.timeline.duration)
                return .number(view.timeline.duration)
            case "add-track", "track":
                let rawAddr = args["address"]?.stringValue ?? target
                guard !rawAddr.isEmpty else { throw CommandError("timeline add-track requires a Bus address (e.g. /node/s1/scale or /macro/a)") }
                let resolved = resolveAddr(rawAddr)
                let lo = args["min"]?.numberValue ?? 0.0
                let hi = args["max"]?.numberValue ?? 1.0
                let tr = view.timeline.addTrack(name: target.isEmpty || target == rawAddr ? nil : target, address: resolved, minValue: lo, maxValue: hi)
                return .object(["name": .string(tr.name), "address": .string(tr.address)])
            case "remove-track":
                guard let idx = view.timeline.tracks.firstIndex(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame || $0.address == target }) else {
                    throw CommandError("no timeline track matching '\(target)'")
                }
                let removed = view.timeline.tracks.remove(at: idx)
                return .string("removed track \(removed.name)")
            case "keyframe", "key":
                let addrOrName = args["address"]?.stringValue ?? target
                guard !addrOrName.isEmpty else { throw CommandError("timeline keyframe requires --target <track> or --address <bus> --time <s> --value <v>") }
                let t = timeArg ?? view.timeline.playhead
                let v = valArg ?? 0.5
                let interp = KeyframeInterpolation.from(name: args["curve"]?.stringValue ?? "bezier") ?? .bezier
                let idx: Int
                if let found = view.timeline.tracks.firstIndex(where: { $0.name.caseInsensitiveCompare(addrOrName) == .orderedSame || $0.address == addrOrName }) {
                    idx = found
                } else {
                    let resolved = resolveAddr(addrOrName)
                    _ = view.timeline.addTrack(address: resolved, minValue: args["min"]?.numberValue ?? min(0, v), maxValue: args["max"]?.numberValue ?? max(1, v))
                    idx = view.timeline.tracks.count - 1
                }
                view.timeline.tracks[idx].upsertKeyframe(TimelineKeyframe(time: t, value: v, interpolation: interp))
                let eval = view.timeline.evaluateCurrentTracks()
                view.applyTimelineUpdates(eval.busUpdates, trackValues: eval.trackValues)
                return .object([
                    "track": .string(view.timeline.tracks[idx].name),
                    "time": .number(t),
                    "value": .number(v),
                    "curve": .string(interp.rawValue),
                ])
            case "trigger", "wait":
                let rawAddr = args["address"]?.stringValue ?? ""
                guard !rawAddr.isEmpty else { throw CommandError("timeline trigger requires --address <bus> --time <s>") }
                let resolved = resolveAddr(rawAddr)
                let t = timeArg ?? view.timeline.playhead
                let rawOp = args["op"]?.stringValue ?? "crossUp"
                guard let op = CueFollowOp.from(name: rawOp) else {
                    throw CommandError("unknown trigger op '\(rawOp)' (use crossUp, crossDown, above/>, below/<, >=, <=)")
                }
                let threshold = valArg ?? 0.5
                let act: TimelineTriggerAction = args["jump"]?.numberValue.map { .jumpTo(max(0, $0)) } ?? .waitUntilMet
                let label = target.isEmpty ? "Wait \(view.timeline.triggers.count + 1)" : target
                let marker = TimelineTriggerMarker(
                    name: label,
                    time: t,
                    condition: CueFollowTrigger(address: resolved, op: op, threshold: threshold),
                    action: act,
                    timeoutSeconds: args["timeout"]?.numberValue
                )
                view.timeline.addTrigger(marker)
                return .object(["name": .string(marker.name), "time": .number(marker.time), "address": .string(resolved), "action": .string(act.label)])
            case "remove-trigger":
                guard let idx = view.timeline.triggers.firstIndex(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame }) else {
                    throw CommandError("no timeline trigger named '\(target)'")
                }
                let removed = view.timeline.triggers[idx]
                view.timeline.removeTrigger(id: removed.id)
                return .string("removed trigger \(removed.name)")
            case "continue", "release":
                if let released = view.timeline.releaseWait() {
                    view.emit("timeline_trigger", ["name": .string(released.name), "address": .string(released.condition.address), "manual": .bool(true)])
                    return .object(["released": .bool(true), "trigger": .string(released.name)])
                }
                return .object(["released": .bool(false)])
            case "node":
                return .string(try view.openTimelineNode(targetName: target.isEmpty ? nil : target))
            case "open":
                self?.showDeckModel?.dockTab = .timeline
                if self?.content?.deck.isHidden == true { self?.toggleShowDeck(nil) }
                return .string("opened Timeline view")
            case "clear":
                view.timeline = TimelineState()
                view.lastTimelineTrackValues.removeAll()
                view.lastTimelineNamedValues.removeAll()
                return .string("cleared timeline")
            default:
                throw CommandError("unknown timeline action '\(action)'")
            }
        }
        registry.register(CommandSpec("layout", "Organize Workbench pane previews in a balanced binary tree (BSP) layout: balance, binary, status",
                                      params: [CommandParam("action", .string, required: false, "balance, binary, or status (default: balance)")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "balance").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch action {
            case "balance", "binary", "tree", "":
                view.arrangeBinaryTree(nil)
                self?.refreshStudio()
                let panes = (view.paneLayout?.panes ?? []).compactMap { view.graph.snapshot.nodes[$0]?.name }
                return .object(["layout": .string("binary_tree"), "panes": .array(panes.map(JSONValue.string))])
            case "status":
                let panes = (view.paneLayout?.panes ?? []).compactMap { view.graph.snapshot.nodes[$0]?.name }
                let depths = view.paneLayout?.leafDepths() ?? [:]
                let maxDepth = depths.values.max() ?? 0
                return .object([
                    "pane_count": .number(Double(panes.count)),
                    "max_depth": .number(Double(maxDepth)),
                    "panes": .array(panes.map(JSONValue.string)),
                ])
            default:
                throw CommandError("unknown layout action '\(action)' (use balance or status)")
            }
        }
        registry.register(CommandSpec("clock", "Configure external clock synchronization (Phase 11.2): MIDI Clock, MTC, SMPTE LTC, and Ableton Link helper",
                                      params: [CommandParam("action", .string, required: false, "status, source, lock, ltc-node, offset, midi-out, link-path, link-state, test-mtc, test-ltc"),
                                               CommandParam("value", .string, required: false, "source name, on/off, audio node name, helper path, or seconds"),
                                               CommandParam("bpm", .number, required: false, "BPM for link-state"),
                                               CommandParam("beats", .number, required: false, "beat position for link-state"),
                                               CommandParam("peers", .number, required: false, "peer count for link-state")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = (args["value"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                self?.refreshStudio()
                self?.refreshDeck()
            }
            switch action {
            case "status", "":
                return .object(view.clockStatusObject())
            case "source", "mode":
                guard let src = ClockSource.from(name: val) else {
                    throw CommandError("unknown clock source '\(val)' (use internal, midi, mtc, ltc, or link)")
                }
                view.setClockSource(src)
                return .object(view.clockStatusObject())
            case "lock":
                let on: Bool = val.isEmpty
                    ? !view.externalClock.lockTimeline
                    : (val.lowercased() == "on" || val.lowercased() == "true" || val == "1")
                view.externalClock.lockTimeline = on
                return .bool(on)
            case "ltc-node", "ltc":
                view.externalClock.ltcNodeName = (val.isEmpty || val.lowercased() == "auto") ? nil : val
                view.refreshLTCAudioTap()
                return .object(view.clockStatusObject())
            case "offset":
                guard let sec = Double(val), sec.isFinite else {
                    throw CommandError("clock offset requires a number in seconds")
                }
                view.externalClock.timecodeOffset = sec
                return .number(sec)
            case "midi-out":
                let on: Bool = val.isEmpty
                    ? !view.externalClock.midiClockOut
                    : (val.lowercased() == "on" || val.lowercased() == "true" || val == "1")
                view.externalClock.midiClockOut = on
                return .bool(on)
            case "link-path":
                view.externalClock.linkHelperCustomPath = val.isEmpty ? nil : val
                if view.externalClock.source == .abletonLink {
                    view.externalClock.source = .abletonLink
                }
                return .object(view.clockStatusObject())
            case "link-state":
                let bpm = args["bpm"]?.numberValue ?? Double(val) ?? view.masterClock.bpm
                let beats = args["beats"]?.numberValue ?? view.masterClock.beatsTotal
                let peers = Int(args["peers"]?.numberValue ?? 1)
                view.externalClock.source = .abletonLink
                view.externalClock.link.injectState(bpm: bpm, beat: beats, peers: peers, playing: true, hostTime: ProcessInfo.processInfo.systemUptime)
                view.syncExternalClock()
                return .object(view.clockStatusObject())
            case "test-mtc":
                let sec = Double(val) ?? 5.0
                let tc = SMPTETimecode.from(seconds: sec, rate: .fps30)
                let hrByte = UInt8((tc.rate.rawValue << 5) | (tc.hours & 0x1F))
                let sysex: [UInt8] = [0xF0, 0x7F, 0x7F, 0x01, 0x01, hrByte, UInt8(tc.minutes), UInt8(tc.seconds), UInt8(tc.frames), 0xF7]
                view.externalClock.source = .mtc
                view.externalClock.handleMIDISysEx(sysex, hostTime: ProcessInfo.processInfo.systemUptime)
                view.syncExternalClock()
                return .object(view.clockStatusObject())
            case "test-ltc":
                let sec = Double(val) ?? 5.0
                let tc = SMPTETimecode.from(seconds: sec, rate: .fps30)
                let pcm = LTCEncoder.encodeFrames(startingAt: tc, count: 4, sampleRate: 48000.0)
                view.externalClock.source = .ltc
                view.externalClock.feedLTCSamples(pcm, sampleRate: 48000.0, hostTime: ProcessInfo.processInfo.systemUptime)
                view.syncExternalClock()
                return .object(view.clockStatusObject())
            default:
                throw CommandError("unknown clock action '\(action)' (use status, source, lock, ltc-node, offset, midi-out, link-path, link-state, test-mtc, test-ltc)")
            }
        }
        registry.register(CommandSpec("surface", "Control the Phase 6.4 Control Surface & per-pane Presentation Mode: list, pin, unpin, present, scope, clear, open, close",
                                      params: [CommandParam("action", .string, required: false, "list, pin, unpin, present, scope, clear, open, or close (default: list)"),
                                               CommandParam("node", .string, required: false, "pane name (or scope name for 'scope')"),
                                               CommandParam("param", .string, required: false, "parameter name to pin/unpin (or 'on'/'off'/'toggle' for present)"),
                                               CommandParam("alias", .string, required: false, "optional display alias for pinned control"),
                                               CommandParam("bank", .string, required: false, "optional bank/group name for pinned control")],
                                      effect: .externalSideEffect)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let nodeArg = args["node"]?.stringValue ?? ""
            let paramArg = args["param"]?.stringValue ?? ""
            let aliasArg = args["alias"]?.stringValue
            let bankArg = args["bank"]?.stringValue
            defer { self?.refreshDeck(); self?.refreshInspector(); self?.refreshStudio() }
            switch action {
            case "pin":
                guard !nodeArg.isEmpty, !paramArg.isEmpty else {
                    throw CommandError("usage: krm surface pin <node> <param> [--alias <label>] [--bank <name>]")
                }
                let resolvedID = try view.node(named: nodeArg)
                let resolvedName = view.nodeName(resolvedID) ?? nodeArg
                view.controlSurface.pin(node: resolvedName, param: paramArg, alias: aliasArg, bank: bankArg)
                return .object(["pinned": .bool(true), "node": .string(resolvedName), "param": .string(paramArg)])
            case "unpin":
                guard !nodeArg.isEmpty, !paramArg.isEmpty else {
                    throw CommandError("usage: krm surface unpin <node> <param>")
                }
                let resolvedID = try view.node(named: nodeArg)
                let resolvedName = view.nodeName(resolvedID) ?? nodeArg
                view.controlSurface.unpin(node: resolvedName, param: paramArg)
                return .object(["pinned": .bool(false), "node": .string(resolvedName), "param": .string(paramArg)])
            case "present", "presentation":
                guard !nodeArg.isEmpty else {
                    throw CommandError("usage: krm surface present <node> [on|off|toggle]")
                }
                let resolvedID = try view.node(named: nodeArg)
                let resolvedName = view.nodeName(resolvedID) ?? nodeArg
                let mode = paramArg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let enabled: Bool
                switch mode {
                case "on", "true", "1":
                    view.controlSurface.setPresentationMode(node: resolvedName, enabled: true)
                    enabled = true
                case "off", "false", "0":
                    view.controlSurface.setPresentationMode(node: resolvedName, enabled: false)
                    enabled = false
                case "", "toggle":
                    enabled = view.controlSurface.togglePresentationMode(node: resolvedName)
                default:
                    throw CommandError("expected on, off, or toggle for presentation mode")
                }
                return .object(["node": .string(resolvedName), "presentation": .bool(enabled)])
            case "scope":
                let val = nodeArg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let parsed = ControlSurfaceState.Scope(rawValue: val) else {
                    throw CommandError("unknown scope '\(nodeArg)'; use auto, pinned, or focused")
                }
                view.controlSurface.scope = parsed
                return .object(["scope": .string(parsed.rawValue)])
            case "clear":
                view.controlSurface.pinned.removeAll()
                view.controlSurface.presentationPanes.removeAll()
                return .string("cleared all pinned controls and presentation modes")
            case "open", "show":
                self?.openControlSurface()
                return .string("opened control surface")
            case "close", "hide":
                if self?.content?.deck.isHidden == false { self?.toggleControlSurface(nil) }
                return .string("closed control surface")
            case "list", "":
                let snapshots = view.controlSurfaceSnapshots().nodes
                let generated = view.controlSurface.controls(from: snapshots)
                return .object([
                    "scope": .string(view.controlSurface.scope.rawValue),
                    "presentationPanes": .array(view.controlSurface.presentationPanes.sorted().map { .string($0) }),
                    "pinnedCount": .number(Double(view.controlSurface.pinned.count)),
                    "controls": .array(generated.map { c in
                        var obj: [String: JSONValue] = [
                            "node": .string(c.nodeName),
                            "param": .string(c.spec.name),
                            "label": .string(c.displayLabel),
                            "pinned": .bool(c.isPinned),
                            "kind": .string({
                                switch c.spec.kind {
                                case .bool: "bool"
                                case .number: "number"
                                case .choice: "choice"
                                case .color: "color"
                                case .text: "text"
                                }
                            }()),
                        ]
                        switch c.value {
                        case .float(let n)?: obj["value"] = .number(n)
                        case .int(let i)?: obj["value"] = .number(Double(i))
                        case .bool(let b)?: obj["value"] = .bool(b)
                        case .string(let s)?: obj["value"] = .string(s)
                        case nil: break
                        }
                        return .object(obj)
                    })
                ])
            default:
                throw CommandError("unknown surface action '\(action)'")
            }
        }
        registry.register(CommandSpec("theme", "List, switch, live-reload config.toml, or import Ghostty themes (`krm theme set krama`, `krm theme import-ghostty <name-or-path>`, `krm theme reload`)",
                                      params: [CommandParam("action", .string, required: false, "list (default), set, import-ghostty, or reload"),
                                               CommandParam("target", .string, required: false, "built-in or Ghostty theme name or file path"),
                                               CommandParam("save", .bool, required: false, "save theme change to config.toml (default true for set/import)")],
                                      effect: .editsGraph)) { [weak self] args in
            guard let self, let view = self.view else { throw CommandError("window not ready") }
            let action = (args["action"]?.stringValue ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let target = args["target"]?.stringValue ?? ""
            let saveFlag = args["save"] != .bool(false)
            switch action {
            case "list", "":
                return .object([
                    "current": .string(view.config.theme.rawValue),
                    "builtin": .array(Theme.choices.map { .string($0.rawValue) }),
                    "ghostty": .array(GhosttyThemeEngine.availableThemes().map(JSONValue.string)),
                    "terminal": .object([
                        "foreground": .string(view.config.terminal.foreground.hex),
                        "background": .string(view.config.terminal.background.hex),
                        "selection": .string(view.config.terminal.selection.hex),
                        "font_family": .string(view.config.terminal.fontFamily),
                        "font_size": .number(view.config.terminal.fontSize),
                    ]),
                ])
            case "reload":
                self.lastConfigMTime = nil
                self.pollConfigLiveReload()
                return .object([
                    "reloaded": .bool(true),
                    "theme": .string(view.config.theme.rawValue),
                    "path": .string(configPath(createIfMissing: false)),
                ])
            case "set":
                guard !target.isEmpty else { throw CommandError("usage: krm theme set <theme-or-ghostty-name>") }
                if let builtIn = Theme(rawValue: target.lowercased()) {
                    let next = view.config.withTheme(builtIn, darkMode: macOSIsDark())
                    self.applyNewConfig(next, saveToFile: saveFlag)
                    return .object(["theme": .string(next.theme.rawValue)])
                }
                let imported = try GhosttyThemeEngine.load(target)
                var next = view.config
                next.theme = .custom
                next.terminal = imported.applied(to: next.terminal)
                self.applyNewConfig(next, saveToFile: saveFlag)
                return .object([
                    "theme": .string("custom"),
                    "imported": .string(imported.name),
                    "foreground": .string(imported.foreground.hex),
                    "background": .string(imported.background.hex),
                    "selection": .string(imported.selection.hex),
                ])
            case "import-ghostty", "ghostty":
                guard !target.isEmpty else { throw CommandError("usage: krm theme import-ghostty <name-or-path>") }
                let imported = try GhosttyThemeEngine.load(target)
                var next = view.config
                next.theme = .custom
                next.terminal = imported.applied(to: next.terminal)
                self.applyNewConfig(next, saveToFile: saveFlag)
                return .object([
                    "theme": .string("custom"),
                    "imported": .string(imported.name),
                    "foreground": .string(imported.foreground.hex),
                    "background": .string(imported.background.hex),
                    "selection": .string(imported.selection.hex),
                ])
            default:
                throw CommandError("theme action must be list, set, import-ghostty, or reload")
            }
        }
        registry.register(CommandSpec("show-mode", "Inspect or toggle Phase 6.5 Show Mode lock (status, on, off --confirm true, toggle)",
                                      params: [CommandParam("action", .string, required: false, "status, on, off, or toggle (default: status)"),
                                               CommandParam("confirm", .bool, required: false, "required true when turning Show Mode off")],
                                      effect: .editsGraph)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let confirmed = args["confirm"] == .bool(true)
            let isCurrentlyActive = view.showModeState.isActive
            switch action {
            case "status", "":
                return .object([
                    "active": .bool(view.showModeState.isActive),
                    "kiosk": .bool(view.showModeState.isKiosk),
                    "allowListCount": .number(Double(view.showModeState.allowList.count)),
                ])
            case "on", "true", "1", "lock":
                self?.setShowMode(true)
                return .object(["active": .bool(true), "kiosk": .bool(view.showModeState.isKiosk)])
            case "off", "false", "0", "unlock":
                if isCurrentlyActive && !confirmed {
                    throw CommandError("turning off Show Mode requires --confirm true")
                }
                self?.setShowMode(false)
                return .object(["active": .bool(false), "kiosk": .bool(false)])
            case "toggle":
                if isCurrentlyActive {
                    guard confirmed else {
                        throw CommandError("turning off Show Mode requires --confirm true")
                    }
                    self?.setShowMode(false)
                    return .object(["active": .bool(false), "kiosk": .bool(false)])
                } else {
                    self?.setShowMode(true)
                    return .object(["active": .bool(true), "kiosk": .bool(view.showModeState.isKiosk)])
                }
            default:
                throw CommandError("unknown show-mode action '\(action)'; use status, on, off, or toggle")
            }
        }
        registry.register(CommandSpec("map", "Control Phase 6.6 SurfaceNode projection mapping: node, corner, mesh, group, aspect, preset, list",
                                      params: [CommandParam("action", .string, required: false, "node, corner, mesh, group, aspect, preset, or list (default: list)"),
                                               CommandParam("surface", .string, required: false, "surface node name or @sel"),
                                               CommandParam("target", .string, required: false, "corner (tl|tr|br|bl), preset name/subcommand, or group index"),
                                               CommandParam("a", .string, required: false, "x coord, preset name, or opacity value"),
                                               CommandParam("b", .number, required: false, "y coord or row index"),
                                               CommandParam("c", .number, required: false, "dx offset (mesh)"),
                                               CommandParam("d", .number, required: false, "dy offset (mesh)"),
                                               CommandParam("slice", .number, required: false, "1-based slice index (default active)")],
                                      effect: .editsGraph)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let surfArg = args["surface"]?.stringValue ?? "@sel"
            let targetArg = args["target"]?.stringValue ?? ""
            let aArg = args["a"]?.stringValue
            let bArg = args["b"]?.numberValue
            let cArg = args["c"]?.numberValue
            let dArg = args["d"]?.numberValue
            let sliceArg = args["slice"]?.numberValue
            defer { self?.refreshInspector(); self?.refreshStudio(); self?.refreshDeck() }

            if action == "node" {
                let nameArg = args["surface"]?.stringValue
                let aspectArg = targetArg.isEmpty ? nil : targetArg
                return .string(try view.openSurface(targetName: nameArg, aspect: aspectArg))
            }

            switch action {
            case "list", "":
                let (surf, name) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                return .object([
                    "surface": .string(name),
                    "aspect": .string(surf.state.aspectTarget.label),
                    "slices": .number(Double(surf.state.slices.count)),
                    "activeSlice": .number(Double(surf.state.activeSliceIndex + 1)),
                    "presets": .array(surf.state.presets.map { .string($0.name) }),
                    "activePreset": surf.state.activePresetName.map { .string($0) } ?? .null,
                ])
            case "corner":
                let (surf, _) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                guard let x = aArg.flatMap(Double.init), x.isFinite, let y = bArg, y.isFinite else {
                    throw CommandError("usage: krm map corner <surface> <tl|tr|br|bl> <x> <y> [--slice N]")
                }
                switch targetArg.lowercased() {
                case "tl":
                    surf.setParam("tl_x", .float(x)); surf.setParam("tl_y", .float(y))
                case "tr":
                    surf.setParam("tr_x", .float(x)); surf.setParam("tr_y", .float(y))
                case "br":
                    surf.setParam("br_x", .float(x)); surf.setParam("br_y", .float(y))
                case "bl":
                    surf.setParam("bl_x", .float(x)); surf.setParam("bl_y", .float(y))
                default:
                    throw CommandError("corner must be tl, tr, br, or bl")
                }
                view.needsPresent = true
                return .object(["corner": .string(targetArg.lowercased()), "x": .number(x), "y": .number(y)])
            case "mesh":
                let (surf, _) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                guard let col = Int(targetArg), let rowD = bArg, rowD.isFinite, let dx = cArg, dx.isFinite, let dy = dArg, dy.isFinite else {
                    throw CommandError("usage: krm map mesh <surface> <col> <row> <dx> <dy> [--slice N]")
                }
                var st = surf.state
                let row = Int(clampingRounded: rowD, to: 0...100)
                st.activeSlice.setMeshOffset(col: col, row: row, dx: dx, dy: dy)
                surf.state = st
                view.needsPresent = true
                return .object(["col": .number(Double(col)), "row": .number(Double(row)), "dx": .number(dx), "dy": .number(dy)])
            case "group":
                let (surf, _) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                guard let g = Int(targetArg), (1...4).contains(g), let op = aArg.flatMap(Double.init), op.isFinite else {
                    throw CommandError("usage: krm map group <surface> <1..4> <opacity>")
                }
                surf.setParam("group\(g)_opacity", .float(op))
                view.needsPresent = true
                return .object(["group": .number(Double(g)), "opacity": .number(min(max(op, 0), 1))])
            case "aspect":
                let (surf, _) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                guard AspectTarget.from(label: targetArg) != nil else {
                    throw CommandError("unknown aspect '\(targetArg)' (try: Native, 16:9, 16:10, 4:3, 9:16, 1:1, 21:9)")
                }
                surf.setParam("aspect", .string(targetArg))
                view.needsPresent = true
                return .object(["aspect": .string(surf.state.aspectTarget.label)])
            case "preset":
                let (surf, _) = try view.surfaceNode(named: surfArg, slice: sliceArg)
                let sub = targetArg.lowercased()
                let presetName = aArg ?? ""
                var st = surf.state
                switch sub {
                case "save":
                    guard !presetName.isEmpty else { throw CommandError("usage: krm map preset <surface> save <name>") }
                    st.savePreset(named: presetName)
                    surf.state = st
                    return .object(["saved": .string(presetName), "presets": .array(st.presets.map { .string($0.name) })])
                case "trigger", "go", "load":
                    guard !presetName.isEmpty, st.triggerPreset(named: presetName) else {
                        throw CommandError("unknown mapping preset '\(presetName)'")
                    }
                    surf.state = st
                    view.needsPresent = true
                    return .object(["triggered": .string(st.activePresetName ?? presetName)])
                case "delete":
                    guard !presetName.isEmpty, st.deletePreset(named: presetName) else {
                        throw CommandError("unknown mapping preset '\(presetName)'")
                    }
                    surf.state = st
                    return .object(["deleted": .string(presetName)])
                case "list", "":
                    return .array(st.presets.map { .string($0.name) })
                default:
                    if st.triggerPreset(named: targetArg) {
                        surf.state = st
                        view.needsPresent = true
                        return .object(["triggered": .string(st.activePresetName ?? targetArg)])
                    }
                    throw CommandError("unknown preset action '\(targetArg)' (use save, trigger, delete, or list)")
                }
            default:
                throw CommandError("unknown map action '\(action)'")
            }
        }
    }
}
