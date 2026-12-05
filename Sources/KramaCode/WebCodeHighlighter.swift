import Foundation

/// Lightweight multi-language syntax highlighter for Phase 8b local web & data buffers
/// (`html`, `css`, `js`, `json`), sharing `GLSLHighlighter.Kind` palette tokens.
public enum WebCodeLanguage: String, Sendable, Equatable {
    case html, css, js, json

    public static func from(extension ext: String) -> WebCodeLanguage? {
        switch ext.lowercased() {
        case "html", "htm", "svg": return .html
        case "css": return .css
        case "js", "mjs", "cjs", "ts": return .js
        case "json": return .json
        default: return nil
        }
    }
}

public enum WebCodeHighlighter {
    private static let jsKeywords: Set<String> = [
        "const", "let", "var", "function", "return", "if", "else", "for", "while", "do",
        "switch", "case", "default", "break", "continue", "class", "extends", "new",
        "import", "export", "from", "async", "await", "try", "catch", "finally", "throw",
        "typeof", "instanceof", "in", "of", "this", "super",
    ]
    private static let jsConstants: Set<String> = ["true", "false", "null", "undefined", "NaN", "Infinity"]
    private static let jsBuiltins: Set<String> = ["window", "document", "console", "Math", "JSON", "Promise", "Array", "Object", "krama"]

    public static func spans(_ text: String, language: WebCodeLanguage) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        switch language {
        case .json: return scanJSON(text)
        case .html: return scanHTML(text)
        case .css: return scanCSS(text)
        case .js: return scanJS(text)
        }
    }

    private static func matchSpans(_ text: String, patterns: [(String, NSRegularExpression.Options, GLSLHighlighter.Kind)]) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var occupied = IndexSet()
        var out: [(NSRange, GLSLHighlighter.Kind)] = []

        for (pat, opts, kind) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: opts) else { continue }
            for m in regex.matches(in: text, options: [], range: full) {
                let r = m.numberOfRanges > 1 ? m.range(at: 1) : m.range
                guard r.location != NSNotFound, r.length > 0 else { continue }
                let idx = r.location..<(r.location + r.length)
                if !occupied.intersects(integersIn: idx) {
                    occupied.insert(integersIn: idx)
                    out.append((r, kind))
                }
            }
        }
        return out.sorted { $0.0.location < $1.0.location }
    }

    private static func scanJSON(_ text: String) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        matchSpans(text, patterns: [
            ("(\"(?:\\\\.|[^\"\\\\])*\")\\s*:", [], .type),
            ("\"(?:\\\\.|[^\"\\\\])*\"", [], .string),
            ("\\b(true|false|null)\\b", [], .constant),
            ("-?\\b\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b", [], .number),
        ])
    }

    private static func scanHTML(_ text: String) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        matchSpans(text, patterns: [
            ("<!--[\\s\\S]*?-->", [], .comment),
            ("\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'", [], .string),
            ("</?([A-Za-z][A-Za-z0-9:-]*)", [], .keyword),
            ("\\b([A-Za-z_:][A-Za-z0-9_.:-]*)\\s*=", [], .type),
            ("&[A-Za-z0-9#]+;", [], .constant),
        ])
    }

    private static func scanCSS(_ text: String) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        matchSpans(text, patterns: [
            ("/\\*[\\s\\S]*?\\*/", [], .comment),
            ("\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'", [], .string),
            ("(@[a-zA-Z-]+)", [], .keyword),
            ("(#[0-9a-fA-F]{3,8})\\b", [], .constant),
            ("(--[a-zA-Z0-9_-]+)\\s*:", [], .function),
            ("([a-z-]+)\\s*:", [], .type),
            ("\\b\\d+(?:\\.\\d+)?(?:px|em|rem|vh|vw|%|s|ms|deg|fr)?\\b", [], .number),
        ])
    }

    private static func scanJS(_ text: String) -> [(range: NSRange, kind: GLSLHighlighter.Kind)] {
        let base = matchSpans(text, patterns: [
            ("//[^\\n]*|/\\*[\\s\\S]*?\\*/", [], .comment),
            ("`(?:\\\\.|[^`\\\\])*`|\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'", [], .string),
            ("\\b(?:0x[0-9a-fA-F]+|\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)\\b", [], .number),
        ])
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var occupied = IndexSet()
        for (r, _) in base {
            occupied.insert(integersIn: r.location..<(r.location + r.length))
        }
        var out = base
        if let identRegex = try? NSRegularExpression(pattern: "\\b([A-Za-z_$][A-Za-z0-9_$]*)\\b", options: []) {
            for m in identRegex.matches(in: text, options: [], range: full) {
                let r = m.range(at: 1)
                let idx = r.location..<(r.location + r.length)
                if occupied.intersects(integersIn: idx) { continue }
                let word = ns.substring(with: r)
                if jsKeywords.contains(word) {
                    out.append((r, .keyword))
                } else if jsConstants.contains(word) {
                    out.append((r, .constant))
                } else if jsBuiltins.contains(word) {
                    out.append((r, .type))
                } else {
                    let nextIdx = r.location + r.length
                    if nextIdx < ns.length, ns.character(at: nextIdx) == 40 { // '('
                        out.append((r, .function))
                    }
                }
            }
        }
        return out.sorted { $0.0.location < $1.0.location }
    }
}
