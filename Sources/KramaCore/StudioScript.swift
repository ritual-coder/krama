import Foundation

/// Deterministic canonical `.studio.toml` graph serializer & `krm studio export-script` emitter
/// (KRAMA_SPEC.md Phase 7 "Done when" & item 4).
///
/// Sorting guarantees that building a graph via interactive Patchbay drags produces the exact
/// same `.studio.toml` output as building the equivalent graph with `krm pipe` and `krm patch`.
public enum StudioGraphSerializer {
    public static func serialize(
        graph: GraphSnapshot,
        patches: [Patch] = [],
        macros: [String: Double] = [:],
        patchbay: PatchbayState? = nil
    ) -> String {
        var out: [String] = []
        out.append("schema_version = 1")
        out.append("")

        let sortedNodes = graph.nodes.values.sorted { $0.name < $1.name }
        for node in sortedNodes {
            out.append("[[nodes]]")
            out.append("name = \(tomlString(node.name))")
            out.append("kind = \(tomlString(node.kind))")
            if let patchbay {
                if patchbay.bypassed.contains(node.id) { out.append("bypassed = true") }
                if patchbay.frozen.contains(node.id) { out.append("frozen = true") }
                if patchbay.pinnedToGlass.contains(node.id) { out.append("pinned = true") }
            }
            let sortedParams = node.params.sorted { $0.key < $1.key }
            if !sortedParams.isEmpty {
                out.append("[nodes.params]")
                for (key, value) in sortedParams {
                    out.append("\(tomlKey(key)) = \(tomlParam(value))")
                }
            }
            out.append("")
        }

        let sortedWires = graph.wires.compactMap { w -> (from: String, fromPort: String, to: String, toPort: String)? in
            guard let f = graph.nodes[w.from]?.name, let t = graph.nodes[w.to]?.name else { return nil }
            return (f, w.fromPort, t, w.toPort)
        }.sorted { ($0.from, $0.fromPort, $0.to, $0.toPort) < ($1.from, $1.fromPort, $1.to, $1.toPort) }

        for w in sortedWires {
            out.append("[[wires]]")
            out.append("from = \(tomlString(w.from))")
            out.append("from_port = \(tomlString(w.fromPort))")
            out.append("to = \(tomlString(w.to))")
            out.append("to_port = \(tomlString(w.toPort))")
            out.append("")
        }

        let sortedPatches = patches.sorted { ($0.target, $0.source) < ($1.target, $1.source) }
        for p in sortedPatches {
            out.append("[[patches]]")
            out.append("source = \(tomlString(p.source))")
            out.append("target = \(tomlString(p.target))")
            if let r = p.range {
                out.append("range_low = \(formatNum(r.lowerBound))")
                out.append("range_high = \(formatNum(r.upperBound))")
            }
            if p.curve != 1 { out.append("curve = \(formatNum(p.curve))") }
            if p.smooth != 0 { out.append("smooth = \(formatNum(p.smooth))") }
            if p.invert { out.append("invert = true") }
            if p.spring != 0 { out.append("spring = \(formatNum(p.spring))") }
            if p.quantize >= 2 { out.append("quantize = \(p.quantize)") }
            if p.hold != 0 { out.append("hold = \(formatNum(p.hold))") }
            out.append("")
        }

        if !macros.isEmpty {
            out.append("[macros]")
            for key in macros.keys.sorted() {
                out.append("\(tomlKey(key)) = \(formatNum(macros[key] ?? 0))")
            }
            out.append("")
        }

        if let patchbay, !patchbay.groups.isEmpty {
            for g in patchbay.groups.sorted(by: { $0.name < $1.name }) {
                let members = g.memberIDs.compactMap { graph.nodes[$0]?.name }.sorted()
                out.append("[[groups]]")
                out.append("name = \(tomlString(g.name))")
                out.append("members = [\(members.map(tomlString).joined(separator: ", "))]")
                out.append("inline_stack = \(g.inlineStack ? "true" : "false")")
                out.append("")
            }
        }

        return out.joined(separator: "\n")
    }

    private static func tomlKey(_ k: String) -> String {
        k.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) ? k : tomlString(k)
    }

    private static func tomlString(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func tomlParam(_ v: ParamValue) -> String {
        switch v {
        case .float(let d): formatNum(d)
        case .int(let i): "\(i)"
        case .bool(let b): b ? "true" : "false"
        case .string(let s): tomlString(s)
        }
    }

    private static func formatNum(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e9 { return String(format: "%.1f", v) }
        return String(format: "%.6g", v)
    }
}

/// Exports a live graph + patches + settings into an executable `krm` bash batch script
/// (`krm studio export-script`, Phase 7 item 4).
public enum StudioScriptExporter {
    public static func exportScript(
        graph: GraphSnapshot,
        patches: [Patch] = [],
        patchbay: PatchbayState? = nil
    ) -> String {
        var lines: [String] = [
            "#!/usr/bin/env bash",
            "set -euo pipefail",
            "# Exported from Krama Patchbay (Phase 7: krm studio export-script)",
            "KRM=\"${KRM:-krm}\"",
            ""
        ]

        let sortedNodes = graph.nodes.values.sorted { $0.name < $1.name }
        for node in sortedNodes {
            if SignalNodeEngine.signalNodeKinds.contains(node.kind) || node.kind == "vision" {
                lines.append("\"$KRM\" node add \(shellQuoted(node.kind)) \(shellQuoted(node.name))")
            } else if case .string(let file)? = node.params["file"], !file.isEmpty {
                lines.append("\"$KRM\" open \(shellQuoted(file))")
            } else if node.kind == "mix" {
                lines.append("\"$KRM\" mix create \(shellQuoted(node.name))")
            } else if node.kind == "surface" {
                lines.append("\"$KRM\" map node \(shellQuoted(node.name))")
            }
            for (k, v) in node.params.sorted(by: { $0.key < $1.key }) where k != "file" {
                lines.append("\"$KRM\" edit \(shellQuoted(node.name)) --\(k) \(shellQuoted(paramArg(v)))")
            }
            if let patchbay {
                if patchbay.bypassed.contains(node.id) { lines.append("\"$KRM\" bypass \(shellQuoted(node.name)) on") }
                if patchbay.frozen.contains(node.id) { lines.append("\"$KRM\" freeze \(shellQuoted(node.name)) on") }
                if patchbay.pinnedToGlass.contains(node.id) { lines.append("\"$KRM\" pin \(shellQuoted(node.name)) on") }
            }
        }

        let sortedWires = graph.wires.compactMap { w -> (from: String, fromPort: String, to: String, toPort: String)? in
            guard let f = graph.nodes[w.from]?.name, let t = graph.nodes[w.to]?.name else { return nil }
            return (f, w.fromPort, t, w.toPort)
        }.sorted { ($0.from, $0.fromPort, $0.to, $0.toPort) < ($1.from, $1.fromPort, $1.to, $1.toPort) }

        if !sortedWires.isEmpty {
            lines.append("")
            for w in sortedWires {
                lines.append("\"$KRM\" connect \(shellQuoted(w.from)) \(shellQuoted(w.to)) \(shellQuoted(w.toPort))")
            }
        }

        if !patches.isEmpty {
            lines.append("")
            for p in patches.sorted(by: { ($0.target, $0.source) < ($1.target, $1.source) }) {
                var cmd = "\"$KRM\" patch \(shellQuoted("\(p.source) -> \(p.target)"))"
                if let r = p.range { cmd += " --range \(r.lowerBound)...\(r.upperBound)" }
                if p.curve != 1 { cmd += " --curve \(p.curve)" }
                if p.smooth != 0 { cmd += " --smooth \(p.smooth)" }
                if p.invert { cmd += " --invert" }
                if p.spring != 0 { cmd += " --spring \(p.spring)" }
                if p.quantize >= 2 { cmd += " --quantize \(p.quantize)" }
                if p.hold != 0 { cmd += " --hold \(p.hold)" }
                lines.append(cmd)
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private static func paramArg(_ v: ParamValue) -> String {
        switch v {
        case .float(let d): "\(d)"
        case .int(let i): "\(i)"
        case .bool(let b): b ? "true" : "false"
        case .string(let s): s
        }
    }
}
