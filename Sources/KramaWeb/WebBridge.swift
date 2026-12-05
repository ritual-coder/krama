import Foundation
import KramaCommands
import KramaCore

/// Messages sent from WebKit page JavaScript (`window.krama`) into Krama.
public enum WebBridgeMessage: Sendable, Equatable {
    case signal(channel: String, value: Double)
    case data(channel: String, payload: JSONValue)
    case subscribe(pattern: String)
    case sendShader(code: String, title: String)
    case selection(text: String)
    case dirtySnapshot

    public static func parse(_ body: Any) -> WebBridgeMessage? {
        guard let dict = body as? [String: Any],
              let type = dict["type"] as? String else { return nil }
        switch type {
        case "signal":
            guard let channel = dict["channel"] as? String, !channel.isEmpty else { return nil }
            let raw = dict["value"]
            let num: Double
            if let d = raw as? Double { num = d }
            else if let n = raw as? NSNumber { num = n.doubleValue }
            else if let b = raw as? Bool { num = b ? 1.0 : 0.0 }
            else if let s = raw as? String, let d = Double(s) { num = d }
            else { return nil }
            guard num.isFinite else { return nil }
            return .signal(channel: channel, value: num)

        case "data":
            guard let channel = dict["channel"] as? String, !channel.isEmpty else { return nil }
            let json = convertToJSONValue(dict["payload"] ?? NSNull())
            return .data(channel: channel, payload: json)

        case "subscribe":
            guard let pattern = dict["pattern"] as? String, !pattern.isEmpty else { return nil }
            return .subscribe(pattern: pattern)

        case "sendShader":
            guard let code = dict["code"] as? String,
                  code.utf8.count <= 1 << 20,
                  !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let rawTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .sendShader(code: code, title: rawTitle.isEmpty ? "web-shader.fs" : String(rawTitle.prefix(128)))

        case "selection":
            let txt = String(((dict["text"] as? String) ?? "").prefix(262_144))
            return .selection(text: txt)

        case "snapshotDirty":
            return .dirtySnapshot

        default:
            return nil
        }
    }

    public static func convertToJSONValue(_ value: Any) -> JSONValue {
        if value is NSNull { return .null }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return .number(num.doubleValue)
        }
        if let str = value as? String { return .string(str) }
        if let arr = value as? [Any] { return .array(arr.map(convertToJSONValue)) }
        if let dict = value as? [String: Any] {
            var out: [String: JSONValue] = [:]
            for (k, v) in dict { out[k] = convertToJSONValue(v) }
            return .object(out)
        }
        return .string(String(describing: value))
    }
}

/// Generates injected `window.krama` JS helpers, active theme CSS variables, and shader extraction scripts.
public enum WebBridge {
    /// JavaScript injected at document start to expose `window.krama` and theme tokens.
    public static func bridgeScript(nodeName: String, palette: Theme.Palette) -> String {
        let escapedNode = escapeSingleQuotedJS(nodeName)
        return """
        (function() {
          if (!window.krama) {
            const listeners = new Map();
            const paramListeners = new Map();
            const post = (msg) => {
              try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.krama) {
                  window.webkit.messageHandlers.krama.postMessage(msg);
                }
              } catch (_) {}
            };
            window.krama = {
              nodeName: '\(escapedNode)',
              params: {},
              emit: function(channel, value) {
                post({ type: 'signal', channel: String(channel), value: Number(value) });
              },
              emitData: function(channel, payload) {
                post({ type: 'data', channel: String(channel), payload: payload === undefined ? null : payload });
              },
              subscribe: function(pattern, fn) {
                const p = String(pattern);
                if (typeof fn === 'function') {
                  if (!listeners.has(p)) listeners.set(p, new Set());
                  listeners.get(p).add(fn);
                }
                post({ type: 'subscribe', pattern: p });
              },
              on: function(pattern, fn) {
                this.subscribe(pattern, fn);
              },
              onParam: function(pattern, fn) {
                const p = String(pattern || '*');
                if (typeof fn !== 'function') return;
                if (!paramListeners.has(p)) paramListeners.set(p, new Set());
                paramListeners.get(p).add(fn);
              },
              sendShader: function(code, title) {
                post({ type: 'sendShader', code: String(code), title: String(title || 'web-shader.fs') });
              },
              markDirty: function() {
                post({ type: 'snapshotDirty' });
              },
              _deliver: function(address, value) {
                for (const [pattern, fns] of listeners.entries()) {
                  if (pattern === '*' || address === pattern || (pattern.endsWith('*') && address.startsWith(pattern.slice(0, -1)))) {
                    fns.forEach(fn => { try { fn(value, address); } catch (_) {} });
                  }
                }
                try {
                  window.dispatchEvent(new CustomEvent('krama:bus', { detail: { address, value } }));
                } catch (_) {}
              },
              _setParam: function(name, value) {
                this.params[name] = value;
                if (paramListeners.has(name)) {
                  paramListeners.get(name).forEach(fn => { try { fn(value, name); } catch (_) {} });
                }
                if (paramListeners.has('*')) {
                  paramListeners.get('*').forEach(fn => { try { fn(value, name); } catch (_) {} });
                }
                try {
                  window.dispatchEvent(new CustomEvent('krama:param', { detail: { name, value, params: this.params } }));
                } catch (_) {}
              },
              _setParams: function(obj) {
                if (!obj || typeof obj !== 'object') return;
                for (const [k, v] of Object.entries(obj)) {
                  this._setParam(k, v);
                }
              }
            };
            const readAnySelection = () => {
              try {
                const sel = window.getSelection ? String(window.getSelection()) : '';
                if (sel && sel.trim().length > 0) return sel;
                const el = document.activeElement;
                if (el && (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') && typeof el.selectionStart === 'number') {
                  const s = el.value.slice(el.selectionStart, el.selectionEnd);
                  if (s && s.trim().length > 0) return s;
                }
                const cmEl = document.querySelector('.CodeMirror');
                if (cmEl && cmEl.CodeMirror && typeof cmEl.CodeMirror.getSelection === 'function') {
                  const s = cmEl.CodeMirror.getSelection();
                  if (s && s.trim().length > 0) return s;
                }
              } catch (_) {}
              return '';
            };
            ['selectionchange', 'mouseup', 'keyup', 'contextmenu'].forEach(ev => {
              document.addEventListener(ev, () => {
                post({ type: 'selection', text: readAnySelection() });
              }, true);
            });
          } else {
            window.krama.nodeName = '\(escapedNode)';
          }
          \(themeVariablesScript(from: palette))
        })();
        """
    }

    /// Generates JavaScript that writes Krama's active theme palette onto `:root` CSS custom properties.
    public static func themeVariablesScript(from pal: Theme.Palette) -> String {
        """
        (function() {
          const r = document.documentElement;
          if (!r) return;
          r.style.colorScheme = '\(pal.isDark ? "dark" : "light")';
          const vars = {
            '--krama-chassis': '\(pal.chassis.hex)',
            '--krama-surface': '\(pal.surface.hex)',
            '--krama-panel': '\(pal.panel.hex)',
            '--krama-raised': '\(pal.raised.hex)',
            '--krama-control': '\(pal.control.hex)',
            '--krama-line': '\(pal.line.hex)',
            '--krama-text': '\(pal.text.hex)',
            '--krama-dim': '\(pal.dim.hex)',
            '--krama-faint': '\(pal.faint.hex)',
            '--krama-accent': '\(pal.accent.hex)',
            '--krama-secondary-accent': '\(pal.secondaryAccent.hex)',
            '--krama-shader': '\(pal.catShader.hex)',
            '--krama-video': '\(pal.catVideo.hex)',
            '--krama-image': '\(pal.catImage.hex)',
            '--krama-audio': '\(pal.catAudio.hex)',
            '--krama-live': '\(pal.catLiveIO.hex)'
          };
          for (const [k, v] of Object.entries(vars)) {
            r.style.setProperty(k, v);
          }
        })();
        """
    }

    /// JavaScript expression returning `JSON.stringify(value)` delivery call for `_deliver`.
    public static func deliverScript(address: String, value: JSONValue) -> String? {
        guard let encoded = encodeJSON(value) else { return nil }
        let escapedAddress = escapeSingleQuotedJS(address)
        return "window.krama && window.krama._deliver('\(escapedAddress)', \(encoded));"
    }

    public static func paramScript(name: String, value: ParamValue) -> String? {
        guard let encoded = encodeJSON(jsonValue(from: value)) else { return nil }
        return "window.krama && window.krama._setParam('\(escapeSingleQuotedJS(name))', \(encoded));"
    }

    public static func paramsScript(_ values: [String: ParamValue]) -> String? {
        guard !values.isEmpty else { return nil }
        let pairs = values.keys.sorted().compactMap { key -> String? in
            guard let k = encodeJSON(.string(key)),
                  let val = values[key],
                  let v = encodeJSON(jsonValue(from: val)) else { return nil }
            return "\(k):\(v)"
        }
        return "window.krama && window.krama._setParams({\(pairs.joined(separator: ","))});"
    }

    private static func jsonValue(from value: ParamValue) -> JSONValue {
        switch value {
        case .float(let d): return .number(d)
        case .int(let i): return .number(Double(i))
        case .bool(let b): return .bool(b)
        case .string(let s): return .string(s)
        }
    }

    private static func escapeSingleQuotedJS(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func encodeJSON(_ value: JSONValue) -> String? {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n.isFinite ? String(n) : "null"
        case .string(let s):
            if let data = try? JSONSerialization.data(withJSONObject: [s]),
               let arr = String(data: data, encoding: .utf8),
               arr.count >= 2 {
                return String(arr.dropFirst().dropLast())
            }
            return "\"\""
        case .array(let items):
            return "[" + items.compactMap(encodeJSON).joined(separator: ",") + "]"
        case .object(let map):
            let pairs = map.keys.sorted().compactMap { key -> String? in
                guard let k = encodeJSON(.string(key)), let v = encodeJSON(map[key] ?? .null) else { return nil }
                return "\(k):\(v)"
            }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    /// Extracts GLSL / Shadertoy source snippets from active page editors (CodeMirror, Monaco, `<textarea>`, `<pre>`, `<script>`).
    public static let extractShaderJS = """
    (function() {
      const title = (document.title || 'web-shader').replace(/[^a-zA-Z0-9._-]+/g, '_').slice(0, 48) || 'web-shader';
      try {
        const cmEl = document.querySelector('.CodeMirror');
        if (cmEl && cmEl.CodeMirror && typeof cmEl.CodeMirror.getValue === 'function') {
          const val = cmEl.CodeMirror.getValue();
          if (val && val.trim().length > 0) return { title: title + '.fs', code: val };
        }
        if (window.monaco && window.monaco.editor && typeof window.monaco.editor.getModels === 'function') {
          const models = window.monaco.editor.getModels();
          if (models && models.length > 0) {
            const val = models[0].getValue();
            if (val && val.trim().length > 0) return { title: title + '.fs', code: val };
          }
        }
        const shaderScript = document.querySelector('script[type*="shader"], script[type*="glsl"]');
        if (shaderScript && shaderScript.textContent && shaderScript.textContent.trim().length > 0) {
          return { title: title + '.fs', code: shaderScript.textContent.trim() };
        }
        const areas = Array.from(document.querySelectorAll('textarea'));
        for (const ta of areas) {
          if (ta.value && (ta.value.includes('mainImage') || ta.value.includes('void main') || ta.value.includes('gl_FragColor'))) {
            return { title: title + '.fs', code: ta.value };
          }
        }
        const blocks = Array.from(document.querySelectorAll('pre code, pre, code'));
        for (const b of blocks) {
          const txt = b.textContent || '';
          if (txt.includes('mainImage') || txt.includes('void main') || txt.includes('gl_FragColor')) {
            return { title: title + '.fs', code: txt.trim() };
          }
        }
      } catch (_) {}
      return null;
    })();
    """
}
