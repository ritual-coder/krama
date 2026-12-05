import Foundation
import KramaCore

/// Node model for inspected JSON documents (Phase 8b collapsible JSON tree view).
public struct JSONTreeItem: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case object, array, string, number, bool, null
    }

    public let id: String
    public let key: String
    public let kind: Kind
    public let summary: String
    public let rawValue: String
    public let children: [JSONTreeItem]
}

/// Parses JSON payloads and renders a themed, collapsible, searchable HTML5 tree document
/// wired to `window.krama` and Krama's active CSS theme variables.
public enum JSONTreeRenderer {
    public static func parse(text: String) throws -> JSONTreeItem {
        let data = Data(text.utf8)
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return buildItem(key: "root", path: "$", value: obj)
    }

    private static func buildItem(key: String, path: String, value: Any) -> JSONTreeItem {
        if let dict = value as? [String: Any] {
            let sorted = dict.keys.sorted()
            let children = sorted.map { k in
                buildItem(key: k, path: "\(path).\(k)", value: dict[k] as Any)
            }
            return JSONTreeItem(
                id: path,
                key: key,
                kind: .object,
                summary: "{\(children.count)}",
                rawValue: "{\(children.count) keys}",
                children: children
            )
        }
        if let arr = value as? [Any] {
            let children = arr.enumerated().map { idx, elem in
                buildItem(key: "[\(idx)]", path: "\(path)[\(idx)]", value: elem)
            }
            return JSONTreeItem(
                id: path,
                key: key,
                kind: .array,
                summary: "[\(children.count)]",
                rawValue: "[\(children.count) items]",
                children: children
            )
        }
        if value is NSNull {
            return JSONTreeItem(id: path, key: key, kind: .null, summary: "null", rawValue: "null", children: [])
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                let b = num.boolValue ? "true" : "false"
                return JSONTreeItem(id: path, key: key, kind: .bool, summary: b, rawValue: b, children: [])
            }
            return JSONTreeItem(id: path, key: key, kind: .number, summary: num.stringValue, rawValue: num.stringValue, children: [])
        }
        if let str = value as? String {
            return JSONTreeItem(id: path, key: key, kind: .string, summary: "\"\(str)\"", rawValue: str, children: [])
        }
        let desc = String(describing: value)
        return JSONTreeItem(id: path, key: key, kind: .string, summary: desc, rawValue: desc, children: [])
    }

    /// Generates an HTML document visualizing a `.json` file or raw JSON string as a collapsible tree.
    public static func htmlDocument(title: String, jsonText: String, palette: Theme.Palette? = nil) -> String {
        let fallbackDark = palette?.isDark ?? true
        let header = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <title>\(escapeHTML(title))</title>
        <style>
        :root {
          color-scheme: \(fallbackDark ? "dark" : "light");
          --bg: var(--krama-surface, \(palette?.surface.hex ?? "#14181F"));
          --panel: var(--krama-panel, \(palette?.panel.hex ?? "#1A1F28"));
          --raised: var(--krama-raised, \(palette?.raised.hex ?? "#222936"));
          --line: var(--krama-line, \(palette?.line.hex ?? "#2F3847"));
          --fg: var(--krama-text, \(palette?.text.hex ?? "#E6ECF5"));
          --dim: var(--krama-dim, \(palette?.dim.hex ?? "#8D99AE"));
          --accent: var(--krama-accent, \(palette?.accent.hex ?? "#4DA6FF"));
          --accent2: var(--krama-secondary-accent, \(palette?.secondaryAccent.hex ?? "#F59E0B"));
          --str: var(--krama-video, \(palette?.catVideo.hex ?? "#34D399"));
          --num: var(--krama-audio, \(palette?.catAudio.hex ?? "#F59E0B"));
        }
        * { box-sizing: border-box; }
        body {
          margin: 0;
          padding: 12px 14px;
          background: var(--bg);
          color: var(--fg);
          font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, monospace;
          font-size: 12px;
          line-height: 1.48;
        }
        .toolbar {
          position: sticky;
          top: 0;
          z-index: 10;
          display: flex;
          align-items: center;
          gap: 6px;
          padding: 6px 8px;
          margin-bottom: 10px;
          background: var(--raised);
          border: 1px solid var(--line);
          border-radius: 6px;
        }
        .title { font-weight: 700; color: var(--accent); margin-right: 4px; white-space: nowrap; }
        .search {
          flex: 1;
          min-width: 80px;
          background: var(--panel);
          color: var(--fg);
          border: 1px solid var(--line);
          border-radius: 4px;
          padding: 3px 7px;
          font: inherit;
          font-size: 11px;
        }
        button {
          background: var(--panel);
          color: var(--fg);
          border: 1px solid var(--line);
          border-radius: 4px;
          padding: 3px 8px;
          font: inherit;
          font-size: 11px;
          cursor: pointer;
        }
        button:hover { border-color: var(--accent); color: var(--accent); }
        details { margin-left: 14px; }
        details.root { margin-left: 0; }
        summary {
          cursor: pointer;
          list-style: none;
          padding: 1px 4px;
          border-radius: 3px;
        }
        summary:hover { background: var(--raised); }
        summary::before {
          content: "▸ ";
          color: var(--dim);
          display: inline-block;
          width: 12px;
        }
        details[open] > summary::before { content: "▾ "; }
        .leaf { margin-left: 26px; padding: 1px 4px; border-radius: 3px; }
        .leaf:hover { background: var(--raised); }
        .key { color: var(--accent); font-weight: 600; }
        .badge { color: var(--dim); font-size: 11px; margin-left: 4px; }
        .val-string { color: var(--str); }
        .val-number { color: var(--num); }
        .val-bool { color: var(--accent2); font-weight: 600; }
        .val-null { color: var(--dim); font-style: italic; }
        .err {
          padding: 12px;
          border: 1px solid #ef4444;
          border-radius: 6px;
          background: rgba(239, 68, 68, 0.10);
          white-space: pre-wrap;
        }
        .hidden { display: none; }
        </style>
        </head>
        <body>
        <div class="toolbar">
          <span class="title">JSON</span>
          <input id="filter" class="search" type="search" placeholder="Filter keys or values…" oninput="filterTree(this.value)">
          <button onclick="setAll(true)">Expand</button>
          <button onclick="setAll(false)">Collapse</button>
        </div>
        """

        let body: String
        do {
            let root = try parse(text: jsonText)
            body = renderNode(root, isRoot: true)
        } catch {
            body = "<div class=\"err\">Invalid JSON: \(escapeHTML(error.localizedDescription))\n\n\(escapeHTML(String(jsonText.prefix(1200))))</div>"
        }

        let script = """
        <script>
        function setAll(open) {
          document.querySelectorAll('details').forEach(d => { d.open = open; });
        }
        function filterTree(q) {
          const needle = (q || '').trim().toLowerCase();
          document.querySelectorAll('[data-node]').forEach(el => {
            if (!needle) { el.classList.remove('hidden'); return; }
            const txt = el.textContent.toLowerCase();
            el.classList.toggle('hidden', !txt.includes(needle));
            if (txt.includes(needle)) {
              let p = el.parentElement;
              while (p) { if (p.tagName === 'DETAILS') p.open = true; p = p.parentElement; }
            }
          });
        }
        function emitLeaf(path, raw) {
          if (window.krama && typeof window.krama.emitData === 'function') {
            window.krama.emitData('json_select', { path: path, value: raw });
          }
        }
        </script>
        </body>
        </html>
        """
        return header + body + script
    }

    private static func renderNode(_ item: JSONTreeItem, isRoot: Bool = false) -> String {
        if item.kind == .object || item.kind == .array {
            let openAttr = isRoot ? " open" : " open"
            let rootCls = isRoot ? "root" : ""
            var html = "<details class=\"\(rootCls)\" data-node\(openAttr)>"
            html += "<summary><span class=\"key\">\(escapeHTML(item.key))</span> <span class=\"badge\">\(escapeHTML(item.summary))</span></summary>"
            for child in item.children {
                html += renderNode(child)
            }
            html += "</details>"
            return html
        }

        let valClass: String
        switch item.kind {
        case .string: valClass = "val-string"
        case .number: valClass = "val-number"
        case .bool: valClass = "val-bool"
        case .null: valClass = "val-null"
        case .object, .array: valClass = "val-null"
        }
        let jsPath = escapeHTML(escapeJS(item.id))
        let jsVal = escapeHTML(escapeJS(item.rawValue))
        return """
        <div class="leaf" data-node onclick="emitLeaf('\(jsPath)', '\(jsVal)')">
          <span class="key">\(escapeHTML(item.key))</span>: <span class="\(valClass)">\(escapeHTML(item.summary))</span>
        </div>
        """
    }

    public static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeJS(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}
