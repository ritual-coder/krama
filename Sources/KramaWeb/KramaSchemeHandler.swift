import Foundation
import KramaCore
import WebKit

/// Resolves custom `krama://` URLs into safe local workspace files, JSON views, or built-in bridge docs.
public enum KramaSchemeResolver {
    public enum Resolved: Equatable {
        case file(URL, mimeType: String)
        case html(String)
        case notFound(String)
    }

    public static func resolve(url: URL, workspaceRoots: [URL] = [], palette: Theme.Palette? = nil) -> Resolved {
        guard url.scheme?.lowercased() == "krama" else {
            return .notFound("unsupported scheme")
        }
        let host = (url.host ?? "").lowercased()
        let rawPath = url.path

        switch host {
        case "welcome", "home", "":
            return .html(welcomeHTML(palette: palette))

        case "file", "local":
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            let candidate: URL?
            if host == "file" {
                let targetPath = decoded.hasPrefix("/") ? decoded : "/" + decoded
                let targetURL = URL(fileURLWithPath: targetPath).resolvingSymlinksInPath().standardizedFileURL
                candidate = isAllowed(fileURL: targetURL, roots: workspaceRoots) ? targetURL : nil
            } else {
                let rel = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                candidate = workspaceRoots.compactMap { root -> URL? in
                    let stdRoot = root.resolvingSymlinksInPath().standardizedFileURL
                    let joined = stdRoot.appendingPathComponent(rel).resolvingSymlinksInPath().standardizedFileURL
                    guard isAllowed(fileURL: joined, roots: [stdRoot]) else { return nil }
                    return FileManager.default.fileExists(atPath: joined.path) ? joined : nil
                }.first
            }

            guard let fileURL = candidate, FileManager.default.isReadableFile(atPath: fileURL.path) else {
                return .notFound("File not accessible: \(decoded)")
            }
            if fileURL.pathExtension.lowercased() == "json" {
                guard let text = readSmallUTF8File(at: fileURL) else {
                    return .notFound("JSON file too large or unreadable: \(decoded)")
                }
                return .html(JSONTreeRenderer.htmlDocument(title: fileURL.lastPathComponent, jsonText: text, palette: palette))
            }
            return .file(fileURL, mimeType: mimeType(forExtension: fileURL.pathExtension))

        case "json":
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            let targetURL = URL(fileURLWithPath: decoded.hasPrefix("/") ? decoded : "/" + decoded).resolvingSymlinksInPath().standardizedFileURL
            guard isAllowed(fileURL: targetURL, roots: workspaceRoots),
                  let text = readSmallUTF8File(at: targetURL) else {
                return .notFound("JSON file unavailable")
            }
            return .html(JSONTreeRenderer.htmlDocument(title: targetURL.lastPathComponent, jsonText: text, palette: palette))

        default:
            return .notFound("unknown krama:// host '\(host)'")
        }
    }

    private static let maxJSONBytes = 10 * 1024 * 1024

    private static func readSmallUTF8File(at url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) <= maxJSONBytes else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func isAllowed(fileURL: URL, roots: [URL]) -> Bool {
        guard !roots.isEmpty else { return false }
        let path = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        return roots.contains { root in
            let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
            if path == rootPath { return true }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return path.hasPrefix(prefix)
        }
    }

    public static func schemeURL(forLocalFile fileURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "krama"
        components.host = "file"
        components.path = fileURL.standardizedFileURL.path
        return components.url
    }

    public static func localFileURL(fromSchemeURL url: URL) -> URL? {
        guard url.scheme?.lowercased() == "krama", url.host?.lowercased() == "file" else { return nil }
        let decoded = url.path.removingPercentEncoding ?? url.path
        let targetPath = decoded.hasPrefix("/") ? decoded : "/" + decoded
        return URL(fileURLWithPath: targetPath).standardizedFileURL
    }

    public static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
        case "json", "gltf": return "application/json; charset=utf-8"
        case "glb": return "model/gltf-binary"
        case "wasm": return "application/wasm"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "txt", "md", "fs", "vs", "glsl", "frag", "vert", "metal": return "text/plain; charset=utf-8"
        case "bin", "hdr", "exr": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }

    public static func welcomeHTML(palette: Theme.Palette? = nil) -> String {
        let dark = palette?.isDark ?? true
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <title>KramaWeb</title>
        <style>
          :root {
            color-scheme: \(dark ? "dark" : "light");
            --bg: var(--krama-surface, \(palette?.surface.hex ?? "#14181F"));
            --panel: var(--krama-panel, \(palette?.panel.hex ?? "#1A1F28"));
            --line: var(--krama-line, \(palette?.line.hex ?? "#2F3847"));
            --fg: var(--krama-text, \(palette?.text.hex ?? "#E6ECF5"));
            --dim: var(--krama-dim, \(palette?.dim.hex ?? "#8D99AE"));
            --accent: var(--krama-accent, \(palette?.accent.hex ?? "#4DA6FF"));
          }
          body { margin: 0; padding: 20px; background: var(--bg); color: var(--fg); font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
          .card { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 14px 16px; margin-bottom: 12px; }
          h2 { margin: 0 0 8px 0; font-size: 14px; color: var(--accent); }
          code { font-family: ui-monospace, Menlo, monospace; font-size: 11px; color: var(--accent); }
          p { margin: 6px 0; font-size: 12px; color: var(--dim); line-height: 1.5; }
        </style>
        </head>
        <body>
          <div class="card">
            <h2>KramaWeb Engine Ready</h2>
            <p>Enter any URL (<code>https://...</code>), open local HTML/CSS/JS/JSON files, or use custom web GUIs with <code>window.krama</code>.</p>
          </div>
          <div class="card">
            <h2>JS ↔ Bus Bridge</h2>
            <p><code>window.krama.emit('cutoff', 0.75)</code> — send a 0..1 signal to wired shader/mix nodes.</p>
            <p><code>window.krama.subscribe('/audio/*', (val, addr) =&gt; ...)</code> — stream Krama audio/MIDI/OSC values into WebGL/Three.js/DOM.</p>
            <p><code>window.krama.sendShader(glsl, 'look.fs')</code> — send extracted shader code straight into a new Krama shader pane.</p>
          </div>
        </body>
        </html>
        """
    }
}

/// WebKit `WKURLSchemeHandler` backing `krama://` URLs inside KramaWeb panes.
@MainActor
public final class KramaSchemeHandler: NSObject, WKURLSchemeHandler {
    public var workspaceRootsProvider: (() -> [URL]) = { [] }
    public var paletteProvider: (() -> Theme.Palette) = { KramaConfig().theme.palette(terminal: KramaConfig().terminal, darkMode: true) }
    private var activeTasks: Set<ObjectIdentifier> = []

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let resolved = KramaSchemeResolver.resolve(
            url: url,
            workspaceRoots: workspaceRootsProvider(),
            palette: paletteProvider()
        )
        switch resolved {
        case .file(let fileURL, let mime):
            let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
            activeTasks.insert(taskID)
            nonisolated(unsafe) let schemeTask = urlSchemeTask
            Task.detached(priority: .userInitiated) {
                let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe)
                await MainActor.run { [weak self] in
                    guard let self, self.activeTasks.remove(taskID) != nil else { return }
                    guard let data else {
                        schemeTask.didFailWithError(URLError(.fileDoesNotExist))
                        return
                    }
                    let response = Self.httpResponse(url: url, mimeType: mime, contentLength: data.count)
                    schemeTask.didReceive(response)
                    schemeTask.didReceive(data)
                    schemeTask.didFinish()
                }
            }

        case .html(let html):
            let data = Data(html.utf8)
            let response = Self.httpResponse(url: url, mimeType: "text/html; charset=utf-8", contentLength: data.count)
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()

        case .notFound(let msg):
            let data = Data("<html><body style='font-family:monospace;padding:16px'>\(JSONTreeRenderer.escapeHTML(msg))</body></html>".utf8)
            let response = Self.httpResponse(url: url, mimeType: "text/html; charset=utf-8", contentLength: data.count, statusCode: 404)
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        }
    }

    private static func httpResponse(url: URL, mimeType: String, contentLength: Int, statusCode: Int = 200) -> URLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mimeType,
                "Content-Length": "\(contentLength)",
                "Cache-Control": "no-store",
            ]
        ) ?? URLResponse(url: url, mimeType: mimeType, expectedContentLength: contentLength, textEncodingName: "utf-8")
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask as AnyObject))
    }
}
