import Foundation
import KramaCommands
import KramaCore

extension AppDelegate {
    /// Signal bus, patching, macros, gamepads, MIDI/OSC learn, clock/transport, stats, and agent launch commands.
    func registerSignalCommands(_ view: CanvasView) {
        registry.register(CommandSpec("patch", "Drive a setting, macro, or OSC address from a source every frame, e.g. krm patch 'audio.bass -> ripple.fs.strength' --range 0 0.03",
                                      params: [CommandParam("patch", .string, "'source -> target'; a source is a node setting, audio.rms/sub/bass/mid/high, midi.cc1, gamepad.lx, macro.intensity, osc.td.fader1, lfo.sine or clock.beat; a target is a node setting, macro.<name>, or osc.<path>"),
                                               CommandParam("range", .string, required: false, "the part of the target's range to sweep, e.g. 0 180"),
                                               CommandParam("curve", .number, required: false, "1 straight, 2 slow start, 0.5 fast start"),
                                               CommandParam("smooth", .number, required: false, "seconds to follow a change; 0 at once"),
                                               CommandParam("invert", .bool, required: false, "true turns it upside down"),
                                               CommandParam("spring", .number, required: false, "spring speed toward target (0 is off)"),
                                               CommandParam("quantize", .number, required: false, "discrete steps across the range (0 is off, 2+ quantizes)"),
                                               CommandParam("hold", .number, required: false, "sample-and-hold interval in seconds (0 is off)")],
                                      effect: .editsGraph)) { args in
            try view.patch(args["patch"]?.stringValue ?? "", range: args["range"]?.stringValue,
                           curve: args["curve"].flatMap { if case .number(let n) = $0 { return n }; return nil },
                           smooth: args["smooth"].flatMap { if case .number(let n) = $0 { return n }; return nil },
                           invert: args["invert"] == .bool(true),
                           spring: args["spring"].flatMap { if case .number(let n) = $0 { return n }; return nil },
                           quantize: args["quantize"].flatMap {
                               if case .number(let n) = $0, n.isFinite {
                                   return Int(min(max(n.rounded(), 0), 1024))
                               }
                               return nil
                           },
                           hold: args["hold"].flatMap { if case .number(let n) = $0 { return n }; return nil })
        }
        registry.register(CommandSpec("macro", "List, read, set (0...1), or delete virtual bus macros (e.g. macro.intensity)",
                                      params: [CommandParam("name", .string, required: false, "macro name (without 'macro.')"),
                                               CommandParam("value", .number, required: false, "value from 0 to 1"),
                                               CommandParam("delete", .string, required: false, "macro name to delete (and remove its patches)")],
                                      effect: .editsGraph)) { args in
            if let del = args["delete"]?.stringValue {
                return try view.setMacro(del, nil, delete: true)
            }
            let val = args["value"].flatMap { if case .number(let n) = $0 { return n }; return nil }
            return try view.setMacro(args["name"]?.stringValue, val)
        }
        registry.register(CommandSpec("gamepad", "List connected gamepads, or inject/read a control value (0...1)",
                                      params: [CommandParam("control", .string, required: false, "control name (lx, ly, rx, ry, lt, rt, lb, rb, a, b, x, y, up, down, left, right)"),
                                               CommandParam("value", .number, required: false, "value from 0 to 1"),
                                               CommandParam("device", .string, required: false, "gamepad device name (default: active or pad1)")],
                                      effect: .editsGraph)) { args in
            let val = args["value"].flatMap { if case .number(let n) = $0 { return n }; return nil }
            return try view.injectGamepad(device: args["device"]?.stringValue, control: args["control"]?.stringValue, value: val)
        }
        registry.register(CommandSpec("unpatch", "Stop driving a setting",
                                      params: [CommandParam("target", .string, "the setting, e.g. ripple.fs.strength")], effect: .editsGraph)) { args in
            try view.unpatch(args["target"]?.stringValue ?? "")
            return .null
        }
        registry.register(CommandSpec("patches", "List the patches", effect: .readOnly)) { _ in
            .array(view.patches.patches.map { .string($0.summary) })
        }
        registry.register(CommandSpec("learn", "Drive a setting from the next MIDI or gamepad control moved or OSC value changed",
                                      params: [CommandParam("target", .string, required: false, "the setting, e.g. ripple.fs.strength"),
                                               CommandParam("cancel", .bool, required: false, "true stops waiting")],
                                      effect: .editsGraph)) { args in
            if args["cancel"] == .bool(true) { return .string(try view.learn(nil)) }
            guard let target = args["target"]?.stringValue else { throw CommandError("name a setting to learn, like krm learn ripple.fs.strength") }
            return .string(try view.learn(target))
        }
        registry.register(CommandSpec("stats", "Frame time, GPU time and MIDI-to-screen latency, in milliseconds",
                                      params: [CommandParam("reset", .bool, required: false, "true starts counting again")],
                                      effect: .editsGraph)) { args in
            if args["reset"] == .bool(true) { view.measurements.reset() }
            return view.stats()
        }
        registry.register(CommandSpec("tempo", "Show or set the clock's tempo in beats a minute (clock.beat, clock.bar)",
                                      params: [CommandParam("bpm", .number, required: false, "20 to 300")], effect: .editsGraph)) { [weak self] args in
            if case .number(let bpm)? = args["bpm"] {
                guard (20...300).contains(bpm) else { throw CommandError("tempo must be from 20 to 300") }
                view.bpm = bpm
                self?.refreshStudio()
            }
            return .number(view.bpm)
        }
        registry.register(CommandSpec("transport", "Control the engine Master Clock transport (status, play, pause, toggle, reset, speed, seek)",
                                      params: [CommandParam("action", .string, required: false, "status (default), play, pause, toggle, reset, speed, or seek"),
                                               CommandParam("value", .number, required: false, "rate multiplier (for speed, -8..8) or seconds (for seek)")],
                                      effect: .editsGraph)) { [weak self] args in
            let action = (args["action"]?.stringValue ?? "status").lowercased()
            switch action {
            case "status", "":
                return .object(view.transportJSON())
            case "play":
                view.playTransport()
            case "pause":
                view.pauseTransport()
            case "toggle":
                view.toggleTransport()
            case "reset":
                view.resetMasterClock()
            case "speed":
                guard case .number(let spd)? = args["value"], (-8...8).contains(spd) else {
                    throw CommandError("transport speed requires a value from -8 to 8, e.g. krm transport speed 0.5")
                }
                view.setTransportSpeed(spd)
            case "seek":
                guard case .number(let sec)? = args["value"], sec.isFinite, sec >= 0 else {
                    throw CommandError("transport seek requires non-negative seconds, e.g. krm transport seek 10")
                }
                view.seekTransport(sec.clampedFinite(to: 0...1e9))
            default:
                throw CommandError("transport action must be status, play, pause, toggle, reset, speed, or seek")
            }
            self?.refreshStudio()
            self?.refreshInspector()
            return .object(view.transportJSON())
        }
        registry.register(CommandSpec("agent", "Start an AI agent (claude, gemini, antigravity, or local/mlx AgentNode) in a new pane with Krama's tools",
                                      params: [CommandParam("agent", .string, required: false, "claude, gemini, antigravity, or local/mlx (default from Settings › Agents)"),
                                               CommandParam("prompt", .string, required: false, "what to ask it first"),
                                               CommandParam("folder", .path, required: false, "where it works (default: the current folder)")],
                                      effect: .externalSideEffect)) { args in
            let chosen = (args["agent"]?.stringValue ?? view.config.agentsDefault).lowercased()
            if chosen == "local" || chosen == "mlx" {
                let name = try view.openAgentNode(prompt: args["prompt"]?.stringValue)
                return .string(name)
            }
            return .string(try view.startAgent(chosen, prompt: args["prompt"]?.stringValue, folder: args["folder"]?.stringValue))
        }
    }
}
