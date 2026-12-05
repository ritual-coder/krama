import Foundation

/// Recursively expands `#include "..."` and `#include <...>` directives for `.metal`, `.glsl`,
/// and `.fs` (ISF) shaders (supporting local relative includes and shared libraries such as LYGIA).
///
/// Search order for an `#include` inside a file:
/// 1. Relative to the including file's folder (confined to that file's allowed root so `..`
///    works inside libraries like `lygia/generative/snoise.msl -> ../math/mod289.msl` without
///    allowing directory traversal outside the project or library root).
/// 2. Explicit `searchPaths` passed to `preprocess(...)`.
/// 3. `configuredSearchPaths` (synced from `config.toml` `[code] include_paths`).
/// 4. `defaultIncludeDirectory` (`~/Library/Application Support/Krama/includes`).
public enum ShaderPreprocessor {
    public struct Result: Sendable, Equatable {
        public var source: String
        /// Canonical URLs of every included file, in first-seen order (used for live-reload watching).
        public var includedFiles: [URL]
        /// Maps GLSL `#line <line> <sourceID>` indices (`1...`) to display names.
        public var sourceNames: [Int: String]
        /// First include error encountered, or `nil` on success.
        public var error: String?

        public init(source: String, includedFiles: [URL] = [], sourceNames: [Int: String] = [:], error: String? = nil) {
            self.source = source
            self.includedFiles = includedFiles
            self.sourceNames = sourceNames
            self.error = error
        }
    }

    public static let maxDepth = 32
    public static let maxExpansions = 512
    public static let maxFileBytes = 1 * 1024 * 1024
    public static let maxTotalBytes = 4 * 1024 * 1024

    private static let searchPathsLock = NSLock()
    private nonisolated(unsafe) static var _configuredSearchPaths: [URL] = []

    /// Extra include search directories synced from `KramaConfig.codeIncludePaths`.
    public static var configuredSearchPaths: [URL] {
        get {
            searchPathsLock.lock()
            defer { searchPathsLock.unlock() }
            return _configuredSearchPaths
        }
        set {
            searchPathsLock.lock()
            defer { searchPathsLock.unlock() }
            _configuredSearchPaths = newValue
        }
    }

    /// Updates `configuredSearchPaths` from raw (possibly `~`-prefixed) path strings.
    public static func setConfiguredSearchPaths(_ paths: [String]) {
        var seen: Set<String> = []
        var urls: [URL] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(url.path).inserted {
                urls.append(url)
            }
        }
        configuredSearchPaths = urls
    }

    /// Standard user include root (`~/Library/Application Support/Krama/includes`).
    /// Placing `lygia/` here makes `#include "lygia/..."` work across all shaders.
    public static var defaultIncludeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Krama/includes", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }

    /// Expands `#include` directives in `source`.
    /// - Parameters:
    ///   - source: Shader source text (with `\r\n` normalized or raw).
    ///   - baseURL: The shader file URL (used for relative includes), or `nil` for unsaved buffers.
    ///   - language: `.metal`, `.glsl`, or `.isf` (determines `#line` syntax and system-header behavior).
    ///   - lineOffset: Number of preamble lines prepended before line 1 of `source`.
    ///   - searchPaths: Additional include roots checked before `configuredSearchPaths` and `defaultIncludeDirectory`.
    public static func preprocess(
        _ source: String,
        baseURL: URL?,
        language: ShaderNode.Language,
        lineOffset: Int = 0,
        searchPaths: [URL] = []
    ) -> Result {
        // Fast path: untouched when there is no `#include` anywhere in the file.
        guard source.contains("include") else {
            return Result(source: source)
        }

        var roots: [URL] = []
        var seenRootPaths: Set<String> = []
        func appendRoot(_ u: URL) {
            let std = u.resolvingSymlinksInPath().standardizedFileURL
            if seenRootPaths.insert(std.path).inserted {
                roots.append(std)
            }
        }
        for p in searchPaths { appendRoot(p) }
        for p in configuredSearchPaths { appendRoot(p) }
        appendRoot(defaultIncludeDirectory)

        let rootFile = baseURL?.resolvingSymlinksInPath().standardizedFileURL
        let rootDir = rootFile?.deletingLastPathComponent()

        var ctx = Context(
            language: language,
            searchRoots: roots,
            rootOffset: lineOffset
        )

        let expanded = ctx.expand(
            text: source,
            currentFile: rootFile,
            currentRoot: rootDir,
            sourceID: 0,
            displayName: "program_source",
            lineShift: lineOffset,
            depth: 0,
            activeStack: rootFile.map { [$0.path] } ?? []
        )

        return Result(
            source: expanded,
            includedFiles: ctx.includedFiles,
            sourceNames: ctx.sourceNames,
            error: ctx.firstError
        )
    }

    // MARK: - Internal Expansion Engine

    private struct Context {
        let language: ShaderNode.Language
        let searchRoots: [URL]
        let rootOffset: Int

        var includedFiles: [URL] = []
        var includedPathSet: Set<String> = []
        var sourceIDs: [String: Int] = [:]
        var sourceNames: [Int: String] = [:]
        var nextSourceID = 1
        var expansionCount = 0
        var totalBytes = 0
        var firstError: String?

        mutating func fail(_ message: String) {
            if firstError == nil { firstError = message }
        }

        mutating func sourceID(for url: URL, displayName: String) -> Int {
            if let existing = sourceIDs[url.path] { return existing }
            let id = nextSourceID
            nextSourceID += 1
            sourceIDs[url.path] = id
            sourceNames[id] = displayName
            return id
        }

        mutating func recordIncluded(_ url: URL) {
            if includedPathSet.insert(url.path).inserted {
                includedFiles.append(url)
            }
        }

        func lineDirective(line: Int, sourceID: Int, displayName: String) -> String {
            if language == .metal {
                let escaped = displayName
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return "#line \(line) \"\(escaped)\""
            } else {
                return "#line \(line) \(sourceID)"
            }
        }

        mutating func expand(
            text: String,
            currentFile: URL?,
            currentRoot: URL?,
            sourceID: Int,
            displayName: String,
            lineShift: Int,
            depth: Int,
            activeStack: [String]
        ) -> String {
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            var out: [String] = []
            out.reserveCapacity(lines.count)
            var inBlockComment = false
            var didExpandAny = false

            for (idx, rawLine) in lines.enumerated() {
                let lineNum = idx + 1
                let lineStr = String(rawLine)

                if !inBlockComment, let directive = parseIncludeDirective(lineStr) {
                    if let resolved = resolveInclude(
                        spec: directive.path,
                        isAngleBracket: directive.isAngleBracket,
                        currentFile: currentFile,
                        currentRoot: currentRoot
                    ) {
                        if activeStack.contains(resolved.file.path) {
                            fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): circular #include \"\(directive.path)\"")
                            out.append("// circular include: \(directive.path)")
                            continue
                        }
                        if depth >= ShaderPreprocessor.maxDepth {
                            fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): #include depth limit exceeded for \"\(directive.path)\"")
                            out.append("// include depth exceeded: \(directive.path)")
                            continue
                        }
                        if expansionCount >= ShaderPreprocessor.maxExpansions {
                            fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): #include expansion limit exceeded")
                            out.append("// include expansion limit exceeded")
                            continue
                        }
                        guard let contents = readSmallUTF8File(at: resolved.file) else {
                            fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): cannot read #include \"\(directive.path)\"")
                            out.append("// unreadable include: \(directive.path)")
                            continue
                        }
                        totalBytes += contents.utf8.count
                        if totalBytes > ShaderPreprocessor.maxTotalBytes {
                            fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): expanded shader exceeds size limit")
                            out.append("// expanded shader size limit exceeded")
                            continue
                        }

                        expansionCount += 1
                        recordIncluded(resolved.file)
                        let childID = self.sourceID(for: resolved.file, displayName: resolved.displayName)
                        let childExpanded = expand(
                            text: contents,
                            currentFile: resolved.file,
                            currentRoot: resolved.allowedRoot,
                            sourceID: childID,
                            displayName: resolved.displayName,
                            lineShift: 0,
                            depth: depth + 1,
                            activeStack: activeStack + [resolved.file.path]
                        )

                        didExpandAny = true
                        out.append(lineDirective(line: 1, sourceID: childID, displayName: resolved.displayName))
                        out.append(childExpanded)
                        out.append(lineDirective(line: lineNum + 1 + lineShift, sourceID: sourceID, displayName: displayName))
                        continue
                    } else if directive.isAngleBracket && language == .metal {
                        // Keep Metal system headers like `#include <metal_stdlib>` or `<simd/simd.h>`.
                        out.append(lineStr)
                        continue
                    } else {
                        fail("\(errorPrefix(displayName: displayName, line: lineNum, isRoot: depth == 0)): cannot find #include \(directive.isAngleBracket ? "<\(directive.path)>" : "\"\(directive.path)\"")")
                        out.append("// missing include: \(directive.path)")
                        continue
                    }
                }

                out.append(lineStr)
                inBlockComment = advanceCommentState(lineStr, inBlockComment: inBlockComment)
            }

            return didExpandAny ? out.joined(separator: "\n") : text
        }

        private func errorPrefix(displayName: String, line: Int, isRoot: Bool) -> String {
            isRoot ? "line \(line)" : "\(displayName):\(line)"
        }

        private struct ResolvedInclude {
            let file: URL
            let allowedRoot: URL
            let displayName: String
        }

        private func resolveInclude(
            spec: String,
            isAngleBracket: Bool,
            currentFile: URL?,
            currentRoot: URL?
        ) -> ResolvedInclude? {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("\0"), !trimmed.hasPrefix("/") else {
                return nil
            }

            // 1. Relative to the current file (for quoted includes or inside an included library file).
            if !isAngleBracket, let currentFile, let currentRoot {
                let candidate = currentFile
                    .deletingLastPathComponent()
                    .appendingPathComponent(trimmed)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                if isRegularReadableFile(candidate) {
                    if isWithin(file: candidate, root: currentRoot) {
                        let rel = relativeDisplayPath(of: candidate, inside: currentRoot) ?? trimmed
                        return ResolvedInclude(file: candidate, allowedRoot: currentRoot, displayName: rel)
                    }
                    for root in searchRoots where isWithin(file: candidate, root: root) {
                        let rel = relativeDisplayPath(of: candidate, inside: root) ?? trimmed
                        return ResolvedInclude(file: candidate, allowedRoot: root, displayName: rel)
                    }
                }
            }

            // 2. Search across configured and default include roots.
            for root in searchRoots {
                let candidate = root
                    .appendingPathComponent(trimmed)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                guard isWithin(file: candidate, root: root), isRegularReadableFile(candidate) else {
                    continue
                }
                let rel = relativeDisplayPath(of: candidate, inside: root) ?? trimmed
                return ResolvedInclude(file: candidate, allowedRoot: root, displayName: rel)
            }

            return nil
        }

        private func isWithin(file: URL, root: URL) -> Bool {
            let fp = file.path
            let rp = root.path.hasSuffix("/") ? root.path : root.path + "/"
            return fp.hasPrefix(rp)
        }

        private func relativeDisplayPath(of file: URL, inside root: URL) -> String? {
            let rp = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard file.path.hasPrefix(rp) else { return nil }
            return String(file.path.dropFirst(rp.count))
        }

        private func isRegularReadableFile(_ url: URL) -> Bool {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  vals.isRegularFile == true else { return false }
            return FileManager.default.isReadableFile(atPath: url.path)
        }

        private func readSmallUTF8File(at url: URL) -> String? {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let size = vals.fileSize, size <= ShaderPreprocessor.maxFileBytes else {
                return nil
            }
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    // MARK: - Lexing Helpers

    private struct IncludeDirective {
        let path: String
        let isAngleBracket: Bool
    }

    /// Parses `#include "foo/bar.glsl"` or `#include <foo/bar.msl>` when it is the directive on `line`.
    private static func parseIncludeDirective(_ line: String) -> IncludeDirective? {
        var idx = line.startIndex
        let end = line.endIndex
        while idx < end && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        guard idx < end, line[idx] == "#" else { return nil }
        idx = line.index(after: idx)
        while idx < end && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        guard line[idx...].hasPrefix("include") else { return nil }
        idx = line.index(idx, offsetBy: 7)
        // Must have whitespace or opening delimiter after `include`.
        guard idx < end else { return nil }
        let afterKeyword = line[idx]
        guard afterKeyword == " " || afterKeyword == "\t" || afterKeyword == "\"" || afterKeyword == "<" else {
            return nil
        }
        while idx < end && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        guard idx < end else { return nil }

        let open = line[idx]
        let close: Character
        let isAngle: Bool
        if open == "\"" {
            close = "\""
            isAngle = false
        } else if open == "<" {
            close = ">"
            isAngle = true
        } else {
            return nil
        }

        idx = line.index(after: idx)
        let pathStart = idx
        while idx < end && line[idx] != close { idx = line.index(after: idx) }
        guard idx < end else { return nil }
        let path = String(line[pathStart..<idx])
        idx = line.index(after: idx)

        // Trailing characters may only be whitespace or a comment.
        while idx < end && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        if idx < end {
            let rest = line[idx...]
            if !rest.hasPrefix("//") && !rest.hasPrefix("/*") {
                return nil
            }
        }
        return IncludeDirective(path: path, isAngleBracket: isAngle)
    }

    /// Advances C/GLSL/MSL block-comment state across a single line.
    private static func advanceCommentState(_ line: String, inBlockComment initial: Bool) -> Bool {
        var inBlock = initial
        var idx = line.startIndex
        let end = line.endIndex
        while idx < end {
            let next = line.index(after: idx)
            if inBlock {
                if line[idx] == "*", next < end, line[next] == "/" {
                    inBlock = false
                    idx = line.index(after: next)
                } else {
                    idx = next
                }
            } else {
                if line[idx] == "/", next < end {
                    if line[next] == "/" {
                        return false  // rest of line is a line comment
                    }
                    if line[next] == "*" {
                        inBlock = true
                        idx = line.index(after: next)
                        continue
                    }
                }
                idx = next
            }
        }
        return inBlock
    }
}
