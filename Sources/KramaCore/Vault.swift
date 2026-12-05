import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Indexed file asset in the Phase 8.4 Vault (`KRAMA_SPEC.md` Step 8.4).
public struct VaultAsset: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case shader
        case image
        case video
        case audio
        case document
        case lut
        case model
        case workspace
        case other
    }

    public var id: String
    public var path: String
    public var fileName: String
    public var folder: String
    public var kind: Kind
    public var ext: String
    public var fileSize: Int64
    public var modifiedAt: Date
    public var contentHash: String?
    public var tags: [String]
    public var palette: [String]
    public var bpm: Double?
    public var smartMeta: String?
    public var width: Int?
    public var height: Int?

    public init(
        id: String,
        path: String,
        fileName: String,
        folder: String,
        kind: Kind,
        ext: String,
        fileSize: Int64,
        modifiedAt: Date,
        contentHash: String? = nil,
        tags: [String] = [],
        palette: [String] = [],
        bpm: Double? = nil,
        smartMeta: String? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.id = id
        self.path = path
        self.fileName = fileName
        self.folder = folder
        self.kind = kind
        self.ext = ext
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.contentHash = contentHash
        self.tags = tags
        self.palette = palette
        self.bpm = bpm
        self.smartMeta = smartMeta
        self.width = width
        self.height = height
    }
}

public enum VaultSmartFolder: String, Codable, CaseIterable, Sendable {
    case all
    case shaders
    case media
    case audio
    case documents
    case luts
    case models
    case workspaces
    case captures
    case duplicates
    case recent

    public var title: String {
        switch self {
        case .all: "All"
        case .shaders: "Shaders"
        case .media: "Media"
        case .audio: "Audio"
        case .documents: "Docs"
        case .luts: "LUTs"
        case .models: "Models"
        case .workspaces: "Studios"
        case .captures: "Captures"
        case .duplicates: "Dupes"
        case .recent: "Recent"
        }
    }
}

public struct VaultQuery: Equatable, Sendable {
    public var text: String
    public var smartFolder: VaultSmartFolder
    public var tags: [String]
    public var colorHex: String?
    public var minBPM: Double?
    public var maxBPM: Double?

    public init(
        text: String = "",
        smartFolder: VaultSmartFolder = .all,
        tags: [String] = [],
        colorHex: String? = nil,
        minBPM: Double? = nil,
        maxBPM: Double? = nil
    ) {
        self.text = text
        self.smartFolder = smartFolder
        self.tags = tags
        self.colorHex = colorHex
        self.minBPM = minBPM
        self.maxBPM = maxBPM
    }
}

public struct VaultManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var folders: [String] = []
    public var assets: [VaultAsset] = []
    public var lastIndexedAt: Date?
    public var lastIndexMs: Double = 0

    public init(schemaVersion: Int = 1, folders: [String] = [], assets: [VaultAsset] = [], lastIndexedAt: Date? = nil, lastIndexMs: Double = 0) {
        self.schemaVersion = schemaVersion
        self.folders = folders
        self.assets = assets
        self.lastIndexedAt = lastIndexedAt
        self.lastIndexMs = lastIndexMs
    }
}

public struct VaultDuplicateGroup: Identifiable, Equatable, Sendable {
    public var id: String { hash }
    public var hash: String
    public var fileSize: Int64
    public var assets: [VaultAsset]
}

/// Persistent Vault file indexer (`~/Library/Application Support/Krama/vault-index.json`),
/// supporting incremental indexing, fuzzy search, dominant colour matching, tags, BPM metadata,
/// duplicate detection, smart folders, cached shader/asset metadata, and `@vault:` context.
public struct VaultStore: Sendable {
    public let supportDirectory: URL
    public var indexURL: URL { supportDirectory.appendingPathComponent("vault-index.json") }
    public var capturesDirectory: URL { supportDirectory.appendingPathComponent("vault-captures", isDirectory: true) }
    public private(set) var manifest = VaultManifest()

    public static var defaultSupportDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/Krama", isDirectory: true)
    }

    public init(supportDirectory: URL = VaultStore.defaultSupportDirectory) {
        self.supportDirectory = supportDirectory
    }

    public mutating func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(VaultManifest.self, from: data) else {
            return
        }
        manifest = decoded
    }

    public func save() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: capturesDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: indexURL, options: .atomic)
    }

    /// Scans all configured folders plus `capturesDirectory`, reusing cached metadata for
    /// unchanged files `(path, fileSize, modifiedAt)` and deduplicating identical paths.
    @discardableResult
    public mutating func reindex(
        folders: [String]? = nil,
        enrichInlineLimit: Int = 64
    ) -> (total: Int, elapsedMs: Double) {
        let t0 = CFAbsoluteTimeGetCurrent()
        if let folders {
            manifest.folders = Self.normalizedFolders(folders)
        }
        let existingByPath = Dictionary(manifest.assets.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })

        var scanRoots: [String] = manifest.folders
        if FileManager.default.fileExists(atPath: capturesDirectory.path) {
            scanRoots.append(capturesDirectory.path)
        }
        scanRoots = Self.normalizedFolders(scanRoots)

        var seenPaths: Set<String> = []
        var nextAssets: [VaultAsset] = []
        nextAssets.reserveCapacity(max(64, existingByPath.count))
        var enrichedCount = 0

        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)

        for root in scanRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            guard FileManager.default.fileExists(atPath: rootURL.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(
                at: rootURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                guard let rv = try? fileURL.resourceValues(forKeys: keySet),
                      rv.isRegularFile == true else { continue }
                let path = fileURL.standardizedFileURL.path
                guard seenPaths.insert(path).inserted else { continue }

                let fileSize = Int64(rv.fileSize ?? 0)
                let modifiedAt = rv.contentModificationDate ?? .distantPast
                let ext = fileURL.pathExtension.lowercased()
                let kind = Self.classifyKind(fileName: fileURL.lastPathComponent, ext: ext)
                guard kind != .other || Self.includeMiscExtension(ext) else { continue }

                let prev = existingByPath[path]
                if var prev,
                   prev.fileSize == fileSize,
                   abs(prev.modifiedAt.timeIntervalSince(modifiedAt)) < 1.0 {
                    // Refresh capture tag if located in captures folder.
                    if path.hasPrefix(capturesDirectory.path) && !prev.tags.contains("capture") {
                        prev.tags.append("capture")
                    }
                    nextAssets.append(prev)
                    continue
                }

                var tags: [String] = prev?.tags ?? []
                if path.hasPrefix(capturesDirectory.path) && !tags.contains("capture") { tags.append("capture") }
                var palette: [String] = []
                var smartMeta: String?
                var w: Int?
                var h: Int?
                let bpm = prev?.bpm ?? Self.parseBPM(from: fileURL.lastPathComponent)

                if enrichedCount < enrichInlineLimit {
                    enrichedCount += 1
                    let enriched = Self.extractLightweightMetadata(url: fileURL, kind: kind)
                    palette = enriched.palette
                    smartMeta = enriched.smartMeta
                    w = enriched.width
                    h = enriched.height
                }

                let asset = VaultAsset(
                    id: Self.stableID(for: path),
                    path: path,
                    fileName: fileURL.lastPathComponent,
                    folder: root,
                    kind: kind,
                    ext: ext,
                    fileSize: fileSize,
                    modifiedAt: modifiedAt,
                    contentHash: nil,
                    tags: tags,
                    palette: palette,
                    bpm: bpm,
                    smartMeta: smartMeta,
                    width: w,
                    height: h
                )
                nextAssets.append(asset)
            }
        }

        manifest.assets = nextAssets
        manifest.lastIndexedAt = Date()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        manifest.lastIndexMs = elapsedMs
        return (nextAssets.count, elapsedMs)
    }

    /// Computes SHA256 hashes only for same-size collisions (`fileSize > 0`) so 10,000+ file vaults
    /// identify exact duplicate files quickly without hashing unique-sized files.
    public mutating func detectDuplicates() -> [VaultDuplicateGroup] {
        var bySize: [Int64: [Int]] = [:]
        for idx in manifest.assets.indices where manifest.assets[idx].fileSize > 0 {
            bySize[manifest.assets[idx].fileSize, default: []].append(idx)
        }

        var byHash: [String: [VaultAsset]] = [:]
        for (size, indices) in bySize where indices.count > 1 {
            for idx in indices {
                if manifest.assets[idx].contentHash == nil {
                    manifest.assets[idx].contentHash = Self.sha256PrefixAndFull(path: manifest.assets[idx].path)
                }
                if let h = manifest.assets[idx].contentHash {
                    byHash["\(size):\(h)", default: []].append(manifest.assets[idx])
                }
            }
        }

        return byHash.values
            .filter { $0.count > 1 }
            .map { group in
                let sorted = group.sorted { $0.path < $1.path }
                return VaultDuplicateGroup(
                    hash: sorted.first?.contentHash ?? "",
                    fileSize: sorted.first?.fileSize ?? 0,
                    assets: sorted
                )
            }
            .sorted { $0.fileSize > $1.fileSize }
    }

    public func duplicateAssetIDs() -> Set<String> {
        var countsBySize: [Int64: Int] = [:]
        for a in manifest.assets where a.fileSize > 0 {
            countsBySize[a.fileSize, default: 0] += 1
        }
        var hashBuckets: [String: [String]] = [:]
        for a in manifest.assets where a.fileSize > 0 && (countsBySize[a.fileSize] ?? 0) > 1 {
            if let h = a.contentHash {
                hashBuckets["\(a.fileSize):\(h)", default: []].append(a.id)
            }
        }
        var dupIDs: Set<String> = []
        for ids in hashBuckets.values where ids.count > 1 {
            dupIDs.formUnion(ids)
        }
        return dupIDs
    }

    public func search(_ query: VaultQuery, limit: Int = 200) -> [VaultAsset] {
        let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedTokens: [String] = []
        var inlineTags: [String] = query.tags.map { $0.lowercased() }
        var inlineColor: RGBColor? = query.colorHex.flatMap(RGBColor.init(hex:))
        var minBPM = query.minBPM
        var maxBPM = query.maxBPM

        for rawTok in trimmed.split(whereSeparator: \.isWhitespace) {
            let tok = String(rawTok)
            let low = tok.lowercased()
            if low.hasPrefix("#") && low.count > 1 {
                inlineTags.append(String(low.dropFirst()))
            } else if low.hasPrefix("color:"), let c = RGBColor(hex: String(low.dropFirst(6))) {
                inlineColor = c
            } else if low.hasPrefix("bpm:"), let v = Double(low.dropFirst(4)) {
                minBPM = minBPM ?? (v - 4)
                maxBPM = maxBPM ?? (v + 4)
            } else {
                parsedTokens.append(low)
            }
        }

        let dupIDs: Set<String> = (query.smartFolder == .duplicates) ? duplicateAssetIDs() : []
        let recentCutoff = Date().addingTimeInterval(-7 * 24 * 3600)

        var scored: [(asset: VaultAsset, score: Int, colorDist: Double)] = []
        scored.reserveCapacity(min(limit * 2, manifest.assets.count))

        for asset in manifest.assets {
            guard matchesSmartFolder(asset, folder: query.smartFolder, dupIDs: dupIDs, recentCutoff: recentCutoff) else {
                continue
            }
            if !inlineTags.isEmpty {
                let lowerTags = Set(asset.tags.map { $0.lowercased() })
                guard inlineTags.allSatisfy({ t in lowerTags.contains(where: { $0.contains(t) }) }) else { continue }
            }
            if minBPM != nil || maxBPM != nil {
                guard let bpm = asset.bpm else { continue }
                if let lo = minBPM, bpm < lo { continue }
                if let hi = maxBPM, bpm > hi { continue }
            }

            var bestColorDist = 0.0
            if let targetColor = inlineColor {
                let candidates = asset.palette.compactMap(RGBColor.init(hex:))
                guard !candidates.isEmpty else { continue }
                let minDist = candidates.map { c -> Double in
                    let dr = c.r - targetColor.r, dg = c.g - targetColor.g, db = c.b - targetColor.b
                    return sqrt(dr * dr + dg * dg + db * db)
                }.min() ?? 999
                guard minDist <= 0.38 else { continue }
                bestColorDist = minDist
            }

            if parsedTokens.isEmpty {
                scored.append((asset, 0, bestColorDist))
                continue
            }

            let nameLow = asset.fileName.lowercased()
            let pathLow = asset.path.lowercased()
            let tagsJoined = asset.tags.joined(separator: " ").lowercased()
            let metaLow = asset.smartMeta?.lowercased() ?? ""
            var totalScore = 0
            var matchedAll = true
            for tok in parsedTokens {
                if let s = Self.fuzzyMatchScore(token: tok, name: nameLow, path: pathLow, tags: tagsJoined, meta: metaLow) {
                    totalScore += s
                } else {
                    matchedAll = false
                    break
                }
            }
            if matchedAll {
                scored.append((asset, totalScore, bestColorDist))
            }
        }

        scored.sort { a, b in
            if inlineColor != nil, abs(a.colorDist - b.colorDist) > 1e-4 {
                return a.colorDist < b.colorDist
            }
            if a.score != b.score { return a.score > b.score }
            if a.asset.modifiedAt != b.asset.modifiedAt { return a.asset.modifiedAt > b.asset.modifiedAt }
            return a.asset.fileName < b.asset.fileName
        }

        return Array(scored.prefix(limit).map(\.asset))
    }

    public func asset(matching query: String) -> VaultAsset? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        if let byID = manifest.assets.first(where: { $0.id.caseInsensitiveCompare(q) == .orderedSame }) { return byID }
        let expanded = (q as NSString).expandingTildeInPath
        if let byPath = manifest.assets.first(where: { $0.path == q || $0.path == expanded }) { return byPath }
        if let byName = manifest.assets.first(where: { $0.fileName.caseInsensitiveCompare(q) == .orderedSame }) { return byName }
        return search(VaultQuery(text: q), limit: 1).first
    }

    public mutating func setTags(_ tags: [String], matching query: String) -> VaultAsset? {
        guard let target = asset(matching: query),
              let idx = manifest.assets.firstIndex(where: { $0.id == target.id }) else { return nil }
        let clean = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        manifest.assets[idx].tags = clean
        return manifest.assets[idx]
    }

    public mutating func setBPM(_ bpm: Double?, matching query: String) -> VaultAsset? {
        guard let target = asset(matching: query),
              let idx = manifest.assets.firstIndex(where: { $0.id == target.id }) else { return nil }
        if let bpm {
            guard bpm.isFinite, (1.0...999.0).contains(bpm) else { return nil }
            manifest.assets[idx].bpm = bpm
        } else {
            manifest.assets[idx].bpm = nil
        }
        return manifest.assets[idx]
    }

    @discardableResult
    public mutating func registerFile(at path: String, folder: String? = nil, tags: [String] = [], bpm: Double? = nil) -> VaultAsset {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let ext = url.pathExtension.lowercased()
        let kind = Self.classifyKind(fileName: url.lastPathComponent, ext: ext)
        let enriched = Self.extractLightweightMetadata(url: url, kind: kind)
        let rootFolder = folder ?? url.deletingLastPathComponent().path

        let item = VaultAsset(
            id: Self.stableID(for: url.path),
            path: url.path,
            fileName: url.lastPathComponent,
            folder: rootFolder,
            kind: kind,
            ext: ext,
            fileSize: Int64(attrs?.fileSize ?? 0),
            modifiedAt: attrs?.contentModificationDate ?? Date(),
            contentHash: nil,
            tags: tags,
            palette: enriched.palette,
            bpm: bpm ?? Self.parseBPM(from: url.lastPathComponent),
            smartMeta: enriched.smartMeta,
            width: enriched.width,
            height: enriched.height
        )
        if let idx = manifest.assets.firstIndex(where: { $0.path == item.path }) {
            manifest.assets[idx] = item
        } else {
            manifest.assets.insert(item, at: 0)
        }
        return item
    }

    /// Expands `@vault:<query>` or `@vault` (`vault:all`) into structured prompt context.
    public func describeReference(_ token: String) -> String? {
        guard token.hasPrefix("vault:") else { return nil }
        let query = String(token.dropFirst("vault:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty || query.lowercased() == "all" {
            guard !manifest.assets.isEmpty else { return "Vault is empty" }
            let preview = manifest.assets.prefix(10).map { a -> String in
                var parts = ["[\(a.kind.rawValue)] \(a.fileName)", a.path]
                if !a.tags.isEmpty { parts.append("#\(a.tags.joined(separator: ",#"))") }
                if let bpm = a.bpm, bpm.isFinite { parts.append("\(Int(clampingRounded: bpm, to: 1...999))bpm") }
                if !a.palette.isEmpty { parts.append("palette:\(a.palette.prefix(3).joined(separator: ","))") }
                return parts.joined(separator: " ")
            }
            return "Vault(\(manifest.assets.count) assets): " + preview.joined(separator: " | ")
        }
        guard let a = asset(matching: query) else { return nil }
        var details = ["kind=\(a.kind.rawValue)", "name=\"\(a.fileName)\"", "file=\"\(a.path)\""]
        if !a.tags.isEmpty { details.append("tags=[\(a.tags.joined(separator: ", "))]") }
        if let bpm = a.bpm { details.append("bpm=\(bpm)") }
        if !a.palette.isEmpty { details.append("palette=[\(a.palette.joined(separator: ", "))]") }
        if let w = a.width, let h = a.height { details.append("size=\(w)x\(h)") }
        if let meta = a.smartMeta, !meta.isEmpty { details.append("meta=\"\(meta)\"") }
        return details.joined(separator: ", ")
    }

    public func allTags() -> [String] {
        Array(Set(manifest.assets.flatMap(\.tags))).sorted()
    }

    // MARK: Internal Helpers

    private func matchesSmartFolder(_ asset: VaultAsset, folder: VaultSmartFolder, dupIDs: Set<String>, recentCutoff: Date) -> Bool {
        switch folder {
        case .all: return true
        case .shaders: return asset.kind == .shader
        case .media: return asset.kind == .image || asset.kind == .video
        case .audio: return asset.kind == .audio
        case .documents: return asset.kind == .document
        case .luts: return asset.kind == .lut
        case .models: return asset.kind == .model
        case .workspaces: return asset.kind == .workspace
        case .captures: return asset.tags.contains("capture") || asset.path.hasPrefix(capturesDirectory.path)
        case .duplicates: return dupIDs.contains(asset.id)
        case .recent: return asset.modifiedAt >= recentCutoff
        }
    }

    public static func classifyKind(fileName: String, ext: String) -> VaultAsset.Kind {
        let lowName = fileName.lowercased()
        if lowName.hasSuffix(".studio.toml") || ext == "krama" { return .workspace }
        if ["fs", "vs", "glsl", "frag", "vert", "metal"].contains(ext) { return .shader }
        if ["png", "jpg", "jpeg", "gif", "webp", "tiff", "tif", "bmp", "heic", "exr", "tga"].contains(ext) { return .image }
        if ["mov", "mp4", "m4v", "webm", "avi"].contains(ext) { return .video }
        if ["wav", "mp3", "aiff", "aif", "m4a", "flac", "aac", "caf"].contains(ext) { return .audio }
        if ["pdf", "md", "markdown", "txt", "text", "log", "pd", "html", "htm", "css", "js", "mjs", "cjs", "json"].contains(ext) { return .document }
        if ["cube", "3dl"].contains(ext) { return .lut }
        if ["usd", "usdz", "usda", "usdc", "obj", "abc", "gltf", "glb", "ply", "stl", "3dm", "step", "stp", "iges", "igs"].contains(ext) { return .model }
        return .other
    }

    private static func includeMiscExtension(_ ext: String) -> Bool {
        ext == "toml" || ext == "json"
    }

    public static func stableID(for path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.prefix(5).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedFolders(_ folders: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in folders {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            if seen.insert(std).inserted { out.append(std) }
        }
        return out
    }

    public static func parseBPM(from fileName: String) -> Double? {
        let low = fileName.lowercased()
        guard let range = low.range(of: #"(\d{2,3}(?:\.\d+)?)\s*bpm"#, options: .regularExpression) else { return nil }
        let matched = String(low[range]).replacingOccurrences(of: "bpm", with: "").trimmingCharacters(in: .whitespaces)
        guard let val = Double(matched), (30...300).contains(val) else { return nil }
        return val
    }

    private static func sha256PrefixAndFull(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func extractLightweightMetadata(url: URL, kind: VaultAsset.Kind) -> (palette: [String], smartMeta: String?, width: Int?, height: Int?) {
        switch kind {
        case .image:
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return ([], nil, nil, nil) }
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let w = props?[kCGImagePropertyPixelWidth] as? Int
            let h = props?[kCGImagePropertyPixelHeight] as? Int
            let palette = MoodboardState.sampleDominantColors(fromImageAt: url.path, maxColors: 4)
            return (palette, nil, w, h)
        case .shader:
            guard let handle = FileHandle(forReadingAtPath: url.path),
                  let data = try? handle.read(upToCount: 2048),
                  let head = String(data: data, encoding: .utf8) else { return ([], nil, nil, nil) }
            try? handle.close()
            if let meta = extractShaderDescription(head) {
                return ([], meta, nil, nil)
            }
            return ([], url.pathExtension.uppercased() + " shader", nil, nil)
        default:
            return ([], nil, nil, nil)
        }
    }

    private static func extractShaderDescription(_ source: String) -> String? {
        if let start = source.range(of: "DESCRIPTION"),
           let quoteStart = source[start.upperBound...].firstIndex(of: "\"") {
            let after = source.index(after: quoteStart)
            if let quoteEnd = source[after...].firstIndex(of: "\"") {
                return String(source[after..<quoteEnd])
            }
        }
        if let header = source.split(separator: "\n").first(where: { $0.contains("//") || $0.contains("/*") }) {
            let cleaned = header
                .replacingOccurrences(of: "/*", with: "")
                .replacingOccurrences(of: "*/", with: "")
                .replacingOccurrences(of: "//", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return String(cleaned.prefix(90)) }
        }
        return nil
    }

    /// Merges concurrent main-actor user edits (tags, BPM, and newly captured files) from `live`
    /// into a finished background-reindexed store so edits never vanish or force a full rescan.
    public mutating func mergeLiveEdits(from live: VaultStore) {
        let liveByID = Dictionary(live.manifest.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seenIDs: Set<String> = []
        seenIDs.reserveCapacity(manifest.assets.count)
        for i in manifest.assets.indices {
            let id = manifest.assets[i].id
            seenIDs.insert(id)
            if let liveAsset = liveByID[id] {
                manifest.assets[i].tags = liveAsset.tags
                manifest.assets[i].bpm = liveAsset.bpm
            }
        }
        let capturesPath = capturesDirectory.standardizedFileURL.path
        for asset in live.manifest.assets where !seenIDs.contains(asset.id) {
            if (asset.folder == capturesPath || asset.tags.contains("capture")),
               FileManager.default.fileExists(atPath: asset.path) {
                manifest.assets.append(asset)
            }
        }
    }

    private static func fuzzyMatchScore(token: String, name: String, path: String, tags: String, meta: String) -> Int? {
        if name.hasPrefix(token) { return 120 }
        if name.contains(token) { return 90 }
        if tags.contains(token) { return 75 }
        if meta.contains(token) { return 60 }
        if path.contains(token) { return 45 }
        // Subsequence fuzzy match on filename (e.g. "glw" matches "glow.glsl")
        var idx = name.startIndex
        for ch in token {
            guard let found = name[idx...].firstIndex(of: ch) else { return nil }
            idx = name.index(after: found)
        }
        return 30
    }
}
