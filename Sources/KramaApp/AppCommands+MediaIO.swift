import Foundation
import KramaCommands
import KramaCore
import KramaRender

extension AppDelegate {
    /// Live video I/O, window capture, NDI, Syphon, display outputs, GPU recording, Mix, and Clip commands.
    func registerMediaIOCommands(_ view: CanvasView) {
        registry.register(CommandSpec("monitor", "Open a universal pass-through Monitor / Data Probe node (optionally wiring a source node directly into it)",
                                      params: [CommandParam("source", .string, required: false, "optional upstream node or node:port to wire into Monitor"),
                                               CommandParam("name", .string, required: false, "optional node name")],
                                      effect: .editsGraph)) { args in
            let monName = try view.openMonitor(targetName: args["name"]?.stringValue)
            if let source = args["source"]?.stringValue, !source.isEmpty {
                _ = try view.connect(source, to: monName, input: "in")
            }
            return .string(monName)
        }
        registry.register(CommandSpec("camera", "List macOS cameras or open a live MacBook / Continuity / USB Camera In node",
                                      params: [CommandParam("action", .string, required: false, "open (default) or list"),
                                               CommandParam("device", .string, required: false, "camera name (default: Auto)"),
                                               CommandParam("name", .string, required: false, "optional node name")],
                                      effect: .editsGraph)) { args in
            let action = (args["action"]?.stringValue ?? "open").lowercased()
            if action == "list" || action == "devices" {
                return .array(CameraInNode.availableDeviceNames().map(JSONValue.string))
            }
            let dev = args["device"]?.stringValue ?? (action == "open" ? "Auto" : action)
            return .string(try view.openCameraIn(device: dev, name: args["name"]?.stringValue))
        }
        registry.register(CommandSpec("syphon", "List active Syphon servers, or add Syphon In / Out / toggle Publish on a pane",
                                      params: [CommandParam("mode", .string, required: false, "list (default), in, out, or publish"),
                                               CommandParam("target", .string, required: false, "server name (for in) or node name / server name (for out/publish)"),
                                               CommandParam("name", .string, required: false, "Syphon server name when connecting out")],
                                      effect: .editsGraph)) { args in
            let mode = (args["mode"]?.stringValue ?? "list").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let customName = args["name"]?.stringValue
            switch mode {
            case "list", "":
                return .array(SyphonDirectory.servers().map { srv in
                    .object(["name": .string(srv.name), "app": .string(srv.appName), "uuid": .string(srv.uuid)])
                })
            case "in":
                return .string(try view.openSyphonIn(server: target))
            case "publish":
                let val = customName ?? "true"
                return try view.edit(target.isEmpty ? "@sel" : target, "publish_syphon", val)
            case "out":
                if !target.isEmpty, let _ = try? view.node(named: target) {
                    let outName = try view.openSyphonOut(serverName: customName ?? target)
                    _ = try view.connect(target, to: outName, input: nil)
                    return .string(outName)
                }
                return .string(try view.openSyphonOut(serverName: customName ?? target))
            default:
                // Treat single bare server query if someone omits 'in'.
                return .array(SyphonDirectory.servers().map { srv in
                    .object(["name": .string(srv.name), "app": .string(srv.appName), "uuid": .string(srv.uuid)])
                })
            }
        }
        registry.register(CommandSpec("windows", "List capturable macOS windows (window_id, pid, app, title, dimensions)", effect: .readOnly)) { _ in
            .array(LiveAppNode.listWindows().map { win in
                .object([
                    "window_id": .number(Double(win.windowID)),
                    "pid": .number(Double(win.pid)),
                    "app": .string(win.appName),
                    "title": .string(win.title),
                    "width": .number(Double(win.width)),
                    "height": .number(Double(win.height)),
                    "on_screen": .bool(win.isOnScreen),
                ])
            })
        }
        registry.register(CommandSpec("capture", "Capture a live macOS window via ScreenCaptureKit, e.g. krm capture Safari or krm capture pid:123",
                                      params: [CommandParam("node", .string, "window title, app name, app:<name>, pid:<id>, or wid:<id>")],
                                      effect: .editsGraph)) { args in
            .string(try view.captureWindow(target: args["node"]?.stringValue ?? ""))
        }
        registry.register(CommandSpec("ndi", "Show NDI runtime status and streams, or create NDI In / Out nodes",
                                      params: [CommandParam("mode", .string, required: false, "status (default), in, or out"),
                                               CommandParam("target", .string, required: false, "NDI stream/source name or node to wire out")],
                                      effect: .editsGraph)) { args in
            let mode = (args["mode"]?.stringValue ?? "status").lowercased()
            let target = args["target"]?.stringValue ?? ""
            switch mode {
            case "status", "":
                return .object([
                    "native_loaded": .bool(NDIRuntime.shared.isNativeLoaded),
                    "loaded_path": NDIRuntime.shared.loadedPath.map(JSONValue.string) ?? .null,
                    "download_url": .string(NDIRuntime.downloadURL),
                    "status": .string(NDIRuntime.shared.statusMessage),
                    "sources": .array(NDIRuntime.shared.availableSources().map(JSONValue.string)),
                ])
            case "in":
                return .string(try view.openNDIIn(source: target))
            case "out":
                if !target.isEmpty, let _ = try? view.node(named: target) {
                    let outName = try view.openNDIOut(streamName: target)
                    _ = try view.connect(target, to: outName, input: nil)
                    return .string(outName)
                }
                return .string(try view.openNDIOut(streamName: target))
            default:
                throw CommandError("ndi mode must be status, in, or out")
            }
        }
        registry.register(CommandSpec("output", "List displays or open/show/blackout an external Output display node",
                                      params: [CommandParam("mode", .string, required: false, "list (default), open, show, blackout, or close"),
                                               CommandParam("target", .string, required: false, "display index/name or 'window' (for open), on/off (for blackout), or node name"),
                                               CommandParam("node", .string, required: false, "source node to connect or target output node")],
                                      effect: .editsGraph)) { args in
            let mode = (args["mode"]?.stringValue ?? "list").lowercased()
            let target = args["target"]?.stringValue ?? ""
            let nodeArg = args["node"]?.stringValue
            switch mode {
            case "list", "":
                return .array(OutputNode.listDisplays().map { d in
                    .object([
                        "index": .number(Double(d.index)),
                        "id": .number(Double(d.screenID)),
                        "name": .string(d.name),
                        "width": .number(Double(d.width)),
                        "height": .number(Double(d.height)),
                        "scale": .number(d.scale),
                        "main": .bool(d.isMain),
                    ])
                })
            case "open":
                let outName = try view.openOutput(target: target)
                if let src = nodeArg, !src.isEmpty {
                    _ = try view.connect(src, to: outName, input: nil)
                }
                return .string(outName)
            case "show":
                let chosen = !target.isEmpty ? target : (nodeArg ?? view.paneRows().first(where: { $0.kind == "output" })?.name)
                if let chosen {
                    _ = try view.edit(chosen, "enabled", "true")
                    return .string(chosen)
                }
                return .string(try view.openOutput())
            case "blackout":
                let on = target.isEmpty ? "true" : target
                let targetOut = nodeArg ?? view.paneRows().first(where: { $0.kind == "output" })?.name ?? "@sel"
                return try view.edit(targetOut, "blackout", on)
            case "close":
                let targetOut = !target.isEmpty ? target : (nodeArg ?? "@sel")
                let outID = try view.node(named: targetOut)
                guard view.panes[outID] is OutputNode else {
                    throw CommandError("'\(view.nodeName(outID) ?? targetOut)' is not an output node")
                }
                try view.remove(named: targetOut)
                return .null
            default:
                throw CommandError("output mode must be list, open, blackout, or close")
            }
        }
        registry.register(CommandSpec("record", "Record any node or full canvas on GPU via AVAssetWriter (ProRes/ProRes4444/HEVC/H.264), with optional audio muxing and deterministic --offline render",
                                      params: [CommandParam("node", .string, required: false, "node to record (omit for full canvas)"),
                                               CommandParam("out", .path, required: false, "output .mov or .mp4 file path"),
                                               CommandParam("codec", .string, required: false, "prores (default), prores4444, hevc, or h264"),
                                               CommandParam("stop", .bool, required: false, "stop active live recording and finalize movie"),
                                               CommandParam("fps", .number, required: false, "target frame rate (e.g. 24, 30, 60; overrides config.recordFPS)"),
                                               CommandParam("audio", .string, required: false, "audio node name to sync and mux into the output file"),
                                               CommandParam("offline", .bool, required: false, "render deterministically frame-by-frame synced to MasterClock & audio (0 dropped frames)"),
                                               CommandParam("duration", .number, required: false, "offline render duration in seconds (defaults to audio node active duration)")],
                                      effect: .externalSideEffect)) { args in
            if args["stop"] == .bool(true) {
                return try view.stopRecording()
            }
            let fps = args["fps"]?.numberValue.map { Int(clampingRounded: $0, to: 1...240) }
            let audioName = args["audio"]?.stringValue
            let offline = args["offline"] == .bool(true)
            let duration = args["duration"]?.numberValue
            if offline {
                return try view.recordOffline(
                    nodeName: args["node"]?.stringValue,
                    outPath: args["out"]?.stringValue,
                    codecName: args["codec"]?.stringValue,
                    fps: fps,
                    audioName: audioName,
                    duration: duration
                )
            }
            return try view.startRecording(
                nodeName: args["node"]?.stringValue,
                outPath: args["out"]?.stringValue,
                codecName: args["codec"]?.stringValue,
                fps: fps,
                audioName: audioName
            )
        }
        registry.register(CommandSpec("mix", "Create a multi-layer MixNode compositor with blend modes and Preview/Program crossfade",
                                      params: [CommandParam("layers", .number, required: false, "number of layers (1..8, default 4)"),
                                               CommandParam("name", .string, required: false, "optional node name")],
                                      effect: .externalSideEffect)) { args in
            let layers = args["layers"]?.numberValue.map { Int(clampingRounded: $0, to: 1...8) } ?? 4
            return .string(try view.openMix(layers: layers, targetName: args["name"]?.stringValue))
        }
        registry.register(CommandSpec("clip", "Open a media or shader file as a beat-synced ClipNode with quantization and autopilot",
                                      params: [CommandParam("file", .path, required: true, "video, shader, or image path"),
                                               CommandParam("muted", .bool, required: false, "mute audio")],
                                      effect: .externalSideEffect)) { args in
            let muted = args["muted"].flatMap { if case .bool(let b) = $0 { return b }; return nil }
            return .string(try view.openClip(path: args["file"]?.stringValue ?? "", muted: muted))
        }
    }
}
