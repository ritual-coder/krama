import AppKit
import Foundation
import KramaCommands
import KramaCore
import KramaRender

extension AppDelegate {
    /// Core canvas, file, shader, inspection, graph-wiring, pane-layout, and history commands.
    func registerGraphCommands(_ view: CanvasView) {
        registry.register(CommandSpec("preview", "Show a file as a node beside the focused pane",
                                      params: [CommandParam("file", .path, "image, video or audio file"),
                                               CommandParam("mute", .bool, required: false, "true plays without sound")],
                                      effect: .editsGraph)) { args in
            .string(try view.preview(path: args["file"]?.stringValue ?? "", muted: args["mute"].flatMap { $0 == .bool(true) }))
        }
        registry.register(CommandSpec("code", "Edit a file's code in a pane; Cmd+S saves it and its shader pane reloads",
                                      params: [CommandParam("file", .path, "a shader (.fs, .vs, .glsl, .frag, .vert, .metal) or other text file")],
                                      effect: .editsGraph)) { args in
            .string(try view.openCode(path: args["file"]?.stringValue ?? ""))
        }
        registry.register(CommandSpec("fork", "Clone a shader, image, video, or document pane to a new file and open it beside the original",
                                      params: [CommandParam("node", .string, required: false, "node name, or @sel (default @sel)"),
                                               CommandParam("out", .path, required: false, "new file path (default <stem>-fork.<ext>)")],
                                      effect: .editsGraph)) { args in
            try view.forkShader(args["node"]?.stringValue ?? "@sel", out: args["out"]?.stringValue)
        }
        registry.register(CommandSpec("kind", "Show the built-in settings of a node kind in /* krama */ header format",
                                      params: [CommandParam("kind", .string, "shader, video, audio, image, text, markdown, pdf or terminal")],
                                      effect: .readOnly)) { args in
            .string(try view.kindHeader(args["kind"]?.stringValue ?? ""))
        }
        registry.register(CommandSpec("new", "Create a starter shader (.metal, .glsl, .frag, .fs) or Three.js sketch (.html)",
                                      params: [CommandParam("file", .path, "new shader or HTML sketch path")],
                                      effect: .externalSideEffect)) { args in
            .string(try view.newShader(path: args["file"]?.stringValue ?? ""))
        }
        registry.register(CommandSpec("check", "Validate a shader's header and compile it without opening a pane",
                                      params: [CommandParam("file", .path, "shader file (.metal, .glsl, .fs)")],
                                      effect: .readOnly)) { args in
            try view.checkShader(path: args["file"]?.stringValue ?? "")
        }
        registry.register(CommandSpec("ls", "List the nodes on the canvas", effect: .readOnly)) { _ in view.listNodes() }
        registry.register(CommandSpec("inspect", "Everything the inspector shows for a pane (or the whole graph when omitted), as data: settings, inputs, drives, OSC sends, shader error, snapshots",
                                      params: [CommandParam("node", .string, required: false, "node name, or @sel for the selected pane (omit for all panes)")],
                                      effect: .readOnly)) { args in
            try view.inspect(args["node"]?.stringValue)
        }
        registry.register(CommandSpec("probe", "Per-node render and cook timing diagnostics (or all nodes when omitted)",
                                      params: [CommandParam("node", .string, required: false, "node name, or @sel (omit for all nodes)")],
                                      effect: .readOnly)) { args in
            try view.probe(args["node"]?.stringValue)
        }
        registry.register(CommandSpec("sel", "Inspect the currently selected pane (what @sel refers to)", effect: .readOnly)) { _ in
            try view.inspect("@sel")
        }
        registry.register(CommandSpec("screenshot", "A picture of the canvas as it looks now, or of one pane; agents see it, krm saves it as a PNG",
                                      params: [CommandParam("node", .string, required: false, "one pane's picture instead of the whole canvas"),
                                               CommandParam("out", .path, required: false, "where to save the PNG (default: krm saves it in the current folder)"),
                                               CommandParam("max", .number, required: false, "longest side in pixels (default from Settings; 0 for full size)")],
                                      effect: .editsGraph)) { args in
            var maxSide = view.config.screenshotMax
            if case .number(let n)? = args["max"] {
                guard n.isFinite else { throw CommandError("screenshot max must be a finite number") }
                maxSide = Int(min(max(n.rounded(), 0), 16384))
            }
            return try view.screenshot(args["node"]?.stringValue, out: args["out"]?.stringValue, maxSide: maxSide)
        }
        registry.register(CommandSpec("get", "Show a node's settings and what each may be",
                                      params: [CommandParam("node", .string, "node name, or @sel for the selected pane")],
                                      effect: .readOnly)) { args in
            try view.settings(of: args["node"]?.stringValue ?? "")
        }
        registry.register(CommandSpec("edit", "Change one setting of a node, e.g. krm edit clip.mov volume 0.5",
                                      params: [CommandParam("node", .string, "node name, or @sel for the selected pane"),
                                               CommandParam("setting", .string, "a setting shown by krm get"),
                                               CommandParam("value", .string, "the new value")],
                                      effect: .editsGraph)) { args in
            try view.edit(args["node"]?.stringValue ?? "", args["setting"]?.stringValue ?? "", args["value"]?.stringValue ?? "")
        }
        registry.register(CommandSpec("rename", "Give a node a new name",
                                      params: [CommandParam("node", .string, "node name, or @sel for the selected pane"),
                                               CommandParam("name", .string, "the new name")],
                                      effect: .editsGraph)) { args in
            try view.rename(args["node"]?.stringValue ?? "", to: args["name"]?.stringValue ?? "")
            return .null
        }
        registry.register(CommandSpec("connect", "Connect any compatible node ports (texture, geometry, data such as mat3d->material or cam3d->camera, and AOVs via `node:port`, e.g. `render3d:depth`)",
                                      params: [CommandParam("from", .string, "source node name, or `node:port` for multi-output nodes (e.g. `render3d:depth`, `mat3d:mat`, `cam3d:cam`)"),
                                               CommandParam("to", .string, "destination node name, or @sel"),
                                               CommandParam("input", .string, required: false, "destination input port name (e.g. material, camera, geometry, gobo, layer1, preview)")],
                                      effect: .editsGraph)) { args in
            try view.connect(args["from"]?.stringValue ?? "", to: args["to"]?.stringValue ?? "", input: args["input"]?.stringValue)
        }
        registry.register(CommandSpec("disconnect", "Empty a node's image input (all of them when none is named)",
                                      // Not called "node": krm would join the optional input into the name.
                                      params: [CommandParam("shader", .string, "the shader, or @sel"),
                                               CommandParam("input", .string, required: false, "which image input")],
                                      effect: .editsGraph)) { args in
            try view.disconnect(args["shader"]?.stringValue ?? "", input: args["input"]?.stringValue)
            return .null
        }
        registry.register(CommandSpec("undo", "Undo the last setting change (a Randomize or Reset counts as one)", effect: .editsGraph)) { _ in
            .string(try view.undoSettings())
        }
        registry.register(CommandSpec("redo", "Redo the last setting change undone", effect: .editsGraph)) { _ in
            .string(try view.redoSettings())
        }
        registry.register(CommandSpec("revert", "Revert one or more recent setting changes (default: 1 step)",
                                      params: [CommandParam("steps", .number, required: false, "number of setting steps to revert (default 1)")],
                                      effect: .editsGraph)) { args in
            var steps = 1
            if case .number(let n)? = args["steps"] { steps = Int(clampingRounded: n, to: 1...10_000) }
            return .string(try view.revertSettings(steps: steps))
        }
        registry.register(CommandSpec("history", "List snapshots of settings (saved with --save or in the Inspector), or put one back with --go",
                                      params: [CommandParam("node", .string, required: false, "only this node's snapshots (or the one to save); @sel for the selected pane"),
                                               CommandParam("go", .number, required: false, "snapshot number to put back"),
                                               CommandParam("save", .bool, required: false, "take a snapshot of the node now"),
                                               CommandParam("name", .string, required: false, "with --save or --rename: the snapshot's name"),
                                               CommandParam("rename", .number, required: false, "snapshot number to give --name (an empty name takes it away)"),
                                               CommandParam("delete", .number, required: false, "snapshot number to delete")],
                                      effect: .editsGraph)) { args in
            if case .number(let number)? = args["go"], let idx = Int(finiteRounded: number, in: 0...1_000_000) {
                return .string(try view.restore(idx))
            }
            if case .number(let number)? = args["delete"], let idx = Int(finiteRounded: number, in: 0...1_000_000) {
                try view.deleteSnapshot(idx)
                return .string("deleted snapshot \(idx)")
            }
            if case .number(let number)? = args["rename"], let idx = Int(finiteRounded: number, in: 0...1_000_000) {
                let newName = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
                guard view.history.rename(idx, to: newName) else { throw CommandError("no snapshot \(idx); krm history lists them") }
                return .string(newName.isEmpty ? "snapshot \(idx) has no name now" : "snapshot \(idx) is now '\(newName)'")
            }
            let name = args["node"]?.stringValue
            if args["save"] == .bool(true) {
                let id = try view.node(named: name ?? "@sel")
                let label = args["name"]?.stringValue.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
                return .string(view.takeSnapshot(id, reason: "saved", name: label).map { "saved snapshot \($0.number)" } ?? "no change since the last snapshot")
            }
            let id = try name.map { try view.node(named: $0) }
            let node = id.flatMap { view.nodeName($0) }
            let entries = view.history.entries.filter { node == nil || $0.node == node }.reversed()
            return .array(entries.map { .string("\($0.number)  \(HistoryFormat.time($0.date))  \($0.node)  \($0.name.map { "'\($0)'" } ?? $0.reason)") })
        }
        registry.register(CommandSpec("minimize", "Minimize a pane to a chip at the bottom, or bring a minimized one back",
                                      params: [CommandParam("node", .string, "node name, as shown by ls")], effect: .editsGraph)) { args in
            let id = try view.node(named: args["node"]?.stringValue ?? "")
            let on = !view.isMinimized(id)
            try view.setMinimized(id, on)
            return .string(on ? "minimized" : "restored")
        }
        registry.register(CommandSpec("move", "Move a pane beside another pane (left, right, top, bottom) or swap the two, as dragging it does",
                                      params: [CommandParam("node", .string, "the pane to move, as shown by ls"),
                                               CommandParam("to", .string, "the pane to put it beside"),
                                               CommandParam("side", .string, required: false, "left, right, top, bottom or swap (default right)")],
                                      effect: .editsGraph)) { args in
            try view.movePane(named: args["node"]?.stringValue ?? "", to: args["to"]?.stringValue ?? "", side: args["side"]?.stringValue ?? "right")
            return .null
        }
        registry.register(CommandSpec("focus", "Show only this pane (a preview: minimize the other previews; a terminal: all other panes); again brings them back",
                                      params: [CommandParam("node", .string, "node name, as shown by ls")], effect: .editsGraph)) { args in
            try view.toggleSolo(try view.node(named: args["node"]?.stringValue ?? ""))
            return .null
        }
        registry.register(CommandSpec("rm", "Remove a node (a terminal's shell is closed)",
                                      params: [CommandParam("node", .string, "node name, as shown by ls")], effect: .editsGraph)) { args in
            try view.remove(named: args["node"]?.stringValue ?? "")
            return .null
        }
        registry.register(CommandSpec("pipe", "Assemble, wire, configure, and bind a multi-stage pipeline, e.g. krm pipe 'syphon:TD |> isf:bloom.fs --intensity=0.8 --bind intensity=/audio/bass |> ndi:Stage1'",
                                      params: [CommandParam("expression", .string, "stage |> stage pipeline expression"),
                                               CommandParam("dry-run", .bool, required: false, "parse and preview stages without mutating the graph")],
                                      effect: .editsGraph)) { args in
            try view.runPipe(expression: args["expression"]?.stringValue ?? "", forceDryRun: args["dry-run"] == .bool(true))
        }
    }
}
