import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Moodboard on the board layer (KRAMA_SPEC.md Phase 8.3):
/// organizes images, video clips, calibrated colour swatches, sticky notes, spatial groups,
/// auto-arrangement, dominant colour sampling, and `@board:` prompt context.
public struct MoodboardItem: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case image
        case clip
        case shader
        case markdown
        case pdf
        case text
        case swatch
        case note
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var filePath: String?
    public var colorHex: String?
    public var noteText: String?
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var groupName: String?
    public var palette: [String]
    public var embeddedBase64: String?
    public var embeddedMimeExtension: String?

    public init(
        id: String = UUID().uuidString.lowercased().prefix(8).description,
        kind: Kind,
        title: String,
        filePath: String? = nil,
        colorHex: String? = nil,
        noteText: String? = nil,
        x: Double = 40,
        y: Double = 40,
        width: Double? = nil,
        height: Double? = nil,
        groupName: String? = nil,
        palette: [String] = [],
        embeddedBase64: String? = nil,
        embeddedMimeExtension: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.filePath = filePath
        self.colorHex = colorHex
        self.noteText = noteText
        self.x = x
        self.y = y
        let defaultSize: (w: Double, h: Double) = switch kind {
        case .image, .clip: (240, 176)
        case .pdf: (210, 260)
        case .shader, .markdown, .text: (250, 184)
        case .swatch: (148, 104)
        case .note: (220, 140)
        }
        self.width = max(80, width ?? defaultSize.w)
        self.height = max(60, height ?? defaultSize.h)
        self.groupName = groupName
        self.palette = palette
        self.embeddedBase64 = embeddedBase64
        self.embeddedMimeExtension = embeddedMimeExtension
    }
}

public struct MoodboardConnector: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var fromID: String
    public var toID: String
    public var label: String?
    public var colorHex: String

    public init(
        id: String = UUID().uuidString.lowercased().prefix(8).description,
        fromID: String,
        toID: String,
        label: String? = nil,
        colorHex: String = "#4D8EFF"
    ) {
        self.id = id
        self.fromID = fromID
        self.toID = toID
        self.label = label
        self.colorHex = colorHex
    }
}

public struct MoodboardGroup: Identifiable, Codable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var colorHex: String
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(name: String, colorHex: String = "#4D8EFF", x: Double = 24, y: Double = 24, width: Double = 320, height: Double = 260) {
        self.name = name
        self.colorHex = colorHex
        self.x = x
        self.y = y
        self.width = max(120, width)
        self.height = max(100, height)
    }
}

public struct MoodboardState: Equatable, Sendable {
    public var items: [MoodboardItem] = []
    public var groups: [MoodboardGroup] = []
    public var connectors: [MoodboardConnector] = []
    public var panX: Double = 0
    public var panY: Double = 0
    public var zoom: Double = 1.0

    public init(items: [MoodboardItem] = [], groups: [MoodboardGroup] = [], connectors: [MoodboardConnector] = [], panX: Double = 0, panY: Double = 0, zoom: Double = 1.0) {
        self.items = items
        self.groups = groups
        self.connectors = connectors
        self.panX = panX
        self.panY = panY
        self.zoom = zoom
    }

    public func item(matching query: String) -> MoodboardItem? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        if let exact = items.first(where: { $0.id.caseInsensitiveCompare(q) == .orderedSame }) { return exact }
        if let byTitle = items.first(where: { $0.title.caseInsensitiveCompare(q) == .orderedSame }) { return byTitle }
        return items.first(where: { $0.title.localizedCaseInsensitiveContains(q) })
    }

    private func nextSlotOrigin() -> (x: Double, y: Double) {
        let idx = items.count
        let col = idx % 4
        let row = idx / 4
        return (40 + Double(col) * 268, 40 + Double(row) * 204)
    }

    private func uniqueID() -> String {
        var candidate = String(UUID().uuidString.lowercased().prefix(8))
        while items.contains(where: { $0.id == candidate }) {
            candidate = String(UUID().uuidString.lowercased().prefix(8))
        }
        return candidate
    }

    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "webm", "avi"]
    public static let shaderExtensions: Set<String> = ["metal", "glsl", "fs", "frag", "vert"]
    public static let markdownExtensions: Set<String> = ["md", "markdown"]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let textExtensions: Set<String> = ["txt", "text", "log"]
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "tif", "gif", "bmp", "exr", "tga"]

    public static let supportedFileExtensions: Set<String> = videoExtensions
        .union(shaderExtensions)
        .union(markdownExtensions)
        .union(pdfExtensions)
        .union(textExtensions)
        .union(imageExtensions)

    public static func inferredKind(forPath path: String, isVideo: Bool? = nil) -> MoodboardItem.Kind {
        if isVideo == true { return .clip }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .clip }
        if shaderExtensions.contains(ext) { return .shader }
        if markdownExtensions.contains(ext) { return .markdown }
        if pdfExtensions.contains(ext) { return .pdf }
        if textExtensions.contains(ext) { return .text }
        return .image
    }

    @discardableResult
    public mutating func addMedia(path: String, x: Double? = nil, y: Double? = nil, isVideo: Bool? = nil) -> MoodboardItem {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let kind = Self.inferredKind(forPath: url.path, isVideo: isVideo)
        let pos = nextSlotOrigin()
        let sampled = kind == .image ? Self.sampleDominantColors(fromImageAt: url.path) : []
        let item = MoodboardItem(
            id: uniqueID(),
            kind: kind,
            title: url.lastPathComponent,
            filePath: url.path,
            colorHex: sampled.first,
            x: x ?? pos.x,
            y: y ?? pos.y,
            palette: sampled
        )
        items.append(item)
        return item
    }

    @discardableResult
    public mutating func addSwatch(hex rawHex: String, title: String? = nil, x: Double? = nil, y: Double? = nil) -> MoodboardItem? {
        guard let rgb = RGBColor(hex: rawHex.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let hex = rgb.hex
        let pos = nextSlotOrigin()
        let item = MoodboardItem(
            id: uniqueID(),
            kind: .swatch,
            title: (title?.isEmpty == false ? title! : hex),
            colorHex: hex,
            x: x ?? pos.x,
            y: y ?? pos.y,
            palette: [hex]
        )
        items.append(item)
        return item
    }

    @discardableResult
    public mutating func addNote(title: String, text: String = "", x: Double? = nil, y: Double? = nil) -> MoodboardItem {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pos = nextSlotOrigin()
        let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
        let initialW: Double = text.count > 260 ? 380 : (text.count > 100 ? 320 : 240)
        let initialH: Double = (text.count > 260 || lineCount > 8) ? 280 : ((text.count > 100 || lineCount > 4) ? 210 : 150)
        let item = MoodboardItem(
            id: uniqueID(),
            kind: .note,
            title: cleanTitle.isEmpty ? "Note \(items.count + 1)" : cleanTitle,
            noteText: text,
            x: x ?? pos.x,
            y: y ?? pos.y,
            width: initialW,
            height: initialH
        )
        items.append(item)
        return item
    }

    @discardableResult
    public mutating func resizeItem(id: String, width: Double, height: Double) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].width = min(max(width, 120), 1600)
        items[idx].height = min(max(height, 80), 1200)
        refreshGroupBounds()
        return true
    }

    @discardableResult
    public mutating func remove(matching query: String) -> Bool {
        if let connIdx = connectors.firstIndex(where: { $0.id.caseInsensitiveCompare(query) == .orderedSame }) {
            connectors.remove(at: connIdx)
            return true
        }
        guard let target = item(matching: query) else { return false }
        items.removeAll { $0.id == target.id }
        connectors.removeAll { $0.fromID == target.id || $0.toID == target.id }
        refreshGroupBounds()
        return true
    }

    @discardableResult
    public mutating func connect(from rawFrom: String, to rawTo: String, label: String? = nil, colorHex: String = "#4D8EFF") -> MoodboardConnector? {
        guard let fromItem = item(matching: rawFrom),
              let toItem = item(matching: rawTo),
              fromItem.id != toItem.id else { return nil }
        if let existing = connectors.first(where: { $0.fromID == fromItem.id && $0.toID == toItem.id }) {
            return existing
        }
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let connector = MoodboardConnector(
            fromID: fromItem.id,
            toID: toItem.id,
            label: (cleanLabel?.isEmpty == false ? cleanLabel : nil),
            colorHex: RGBColor(hex: colorHex)?.hex ?? "#4D8EFF"
        )
        connectors.append(connector)
        return connector
    }

    @discardableResult
    public mutating func disconnect(matching query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }
        let before = connectors.count
        connectors.removeAll { c in
            c.id.caseInsensitiveCompare(q) == .orderedSame
                || c.fromID.caseInsensitiveCompare(q) == .orderedSame
                || c.toID.caseInsensitiveCompare(q) == .orderedSame
                || (c.label?.localizedCaseInsensitiveContains(q) == true)
        }
        if connectors.count == before, let target = item(matching: q) {
            connectors.removeAll { $0.fromID == target.id || $0.toID == target.id }
        }
        return connectors.count != before
    }

    /// Reads linked files into portable base64 payloads inside the workspace (`embed` mode).
    @discardableResult
    public mutating func embedAssets(maxBytes: Int = 15 * 1024 * 1024) -> Int {
        var embeddedCount = 0
        for i in items.indices {
            guard let path = items[i].filePath, !path.isEmpty,
                  items[i].embeddedBase64 == nil else { continue }
            let fileURL = URL(fileURLWithPath: path)
            guard let rv = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  rv.isRegularFile == true,
                  let sz = rv.fileSize, sz <= maxBytes,
                  let data = try? Data(contentsOf: fileURL),
                  data.count <= maxBytes else { continue }
            items[i].embeddedBase64 = data.base64EncodedString()
            items[i].embeddedMimeExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
            embeddedCount += 1
        }
        return embeddedCount
    }

    /// Removes inline base64 payloads so `.studio.toml` keeps lightweight path links (`link` mode).
    @discardableResult
    public mutating func stripEmbeddedAssets() -> Int {
        var cleared = 0
        for i in items.indices where items[i].embeddedBase64 != nil {
            items[i].embeddedBase64 = nil
            items[i].embeddedMimeExtension = nil
            cleared += 1
        }
        return cleared
    }

    /// Materializes embedded base64 payloads onto disk when original linked paths are missing on this machine.
    public mutating func materializeEmbeddedAssetsIfNeeded(into directory: URL? = nil) {
        let baseDir = directory ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("krama-embedded", isDirectory: true)
        for i in items.indices {
            guard let b64 = items[i].embeddedBase64, !b64.isEmpty,
                  let data = Data(base64Encoded: b64) else { continue }
            if let existing = items[i].filePath, FileManager.default.fileExists(atPath: existing) {
                continue
            }
            try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let rawExt = items[i].embeddedMimeExtension ?? ""
            let ext = (!rawExt.isEmpty && rawExt.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }) ? rawExt : "bin"
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let dest = baseDir.appendingPathComponent("\(digest).\(ext)")
            if !FileManager.default.fileExists(atPath: dest.path) {
                try? data.write(to: dest, options: .atomic)
            }
            items[i].filePath = dest.path
        }
    }

    /// Converts an extracted palette (`["#RRGGBB", ...]`) into evenly spaced `RampNode` stops (`pos:#RRGGBB,...`).
    public static func rampStopsString(fromPalette hexes: [String]) -> String? {
        let valid = hexes.compactMap { RGBColor(hex: $0)?.hex }.prefix(16)
        guard !valid.isEmpty else { return nil }
        let stopsColors = valid.count == 1 ? [valid[0], valid[0]] : Array(valid)
        let denom = Double(max(1, stopsColors.count - 1))
        return stopsColors.enumerated().map { idx, hex in
            let p = (Double(idx) / denom * 1000).rounded() / 1000
            let posText = p == p.rounded() ? String(Int(p)) : String(format: "%.3g", p)
            return "\(posText):\(hex)"
        }.joined(separator: ",")
    }

    public mutating func move(matching query: String, x: Double, y: Double) -> Bool {
        guard let target = item(matching: query),
              let idx = items.firstIndex(where: { $0.id == target.id }) else { return false }
        items[idx].x = x
        items[idx].y = y
        refreshGroupBounds()
        return true
    }

    @discardableResult
    public mutating func sampleItemColors(matching query: String, createSwatches: Bool = false) -> [String] {
        guard let target = item(matching: query),
              let idx = items.firstIndex(where: { $0.id == target.id }) else { return [] }
        let colors: [String]
        if let path = items[idx].filePath, items[idx].kind == .image {
            colors = Self.sampleDominantColors(fromImageAt: path)
        } else if let hex = items[idx].colorHex, let rgb = RGBColor(hex: hex) {
            colors = [rgb.hex]
        } else {
            colors = []
        }
        items[idx].palette = colors
        if let first = colors.first { items[idx].colorHex = first }
        if createSwatches && !colors.isEmpty {
            let startX = items[idx].x
            let startY = items[idx].y + items[idx].height + 16
            for (i, hex) in colors.enumerated() {
                _ = addSwatch(hex: hex, title: "\(items[idx].title) #\(i + 1)", x: startX + Double(i) * 158, y: startY)
            }
        }
        return colors
    }

    @discardableResult
    public mutating func groupItems(named rawName: String, queries: [String], colorHex: String = "#4D8EFF") -> MoodboardGroup? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let resolvedIDs = Set(queries.compactMap { item(matching: $0)?.id })
        guard !resolvedIDs.isEmpty else { return nil }
        for i in items.indices where resolvedIDs.contains(items[i].id) {
            items[i].groupName = name
        }
        if !groups.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            groups.append(MoodboardGroup(name: name, colorHex: RGBColor(hex: colorHex)?.hex ?? "#4D8EFF"))
        }
        refreshGroupBounds()
        return groups.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
    }

    @discardableResult
    public mutating func ungroup(named name: String) -> Bool {
        let countBefore = groups.count
        groups.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        for i in items.indices where items[i].groupName?.caseInsensitiveCompare(name) == .orderedSame {
            items[i].groupName = nil
        }
        return groups.count != countBefore
    }

    public mutating func refreshGroupBounds() {
        for gi in groups.indices {
            let groupName = groups[gi].name
            let members = items.filter { $0.groupName?.caseInsensitiveCompare(groupName) == .orderedSame }
            guard !members.isEmpty else { continue }
            let minX = members.map(\.x).min() ?? 40
            let minY = members.map(\.y).min() ?? 40
            let maxX = members.map { $0.x + $0.width }.max() ?? (minX + 240)
            let maxY = members.map { $0.y + $0.height }.max() ?? (minY + 180)
            groups[gi].x = minX - 18
            groups[gi].y = minY - 34
            groups[gi].width = max(160, (maxX - minX) + 36)
            groups[gi].height = max(120, (maxY - minY) + 52)
        }
        groups.removeAll { g in !items.contains(where: { $0.groupName?.caseInsensitiveCompare(g.name) == .orderedSame }) }
    }

    /// Organizes grouped items into compact clusters and ungrouped items into a clean 4-column grid.
    public mutating func autoArrange(columns: Int = 4, spacing: Double = 24) {
        let cols = max(1, columns)
        var cursorY = 40.0

        for group in groups.sorted(by: { $0.name < $1.name }) {
            let memberIndices = items.indices.filter { items[$0].groupName == group.name }
            guard !memberIndices.isEmpty else { continue }
            cursorY += 36
            var colX = 48.0
            var rowH = 0.0
            for (k, idx) in memberIndices.enumerated() {
                if k > 0 && k % cols == 0 {
                    cursorY += rowH + spacing
                    colX = 48.0
                    rowH = 0.0
                }
                items[idx].x = colX
                items[idx].y = cursorY
                colX += items[idx].width + spacing
                rowH = max(rowH, items[idx].height)
            }
            cursorY += rowH + spacing * 2.0
        }

        let ungroupedIndices = items.indices.filter { items[$0].groupName == nil || items[$0].groupName?.isEmpty == true }
        var colX = 40.0
        var rowH = 0.0
        for (k, idx) in ungroupedIndices.enumerated() {
            if k > 0 && k % cols == 0 {
                cursorY += rowH + spacing
                colX = 40.0
                rowH = 0.0
            }
            items[idx].x = colX
            items[idx].y = cursorY
            colX += items[idx].width + spacing
            rowH = max(rowH, items[idx].height)
        }
        refreshGroupBounds()
    }

    private static func fileExcerpt(at path: String, maxChars: Int = 180) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 2048),
              let raw = String(data: data, encoding: .utf8) else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > maxChars ? String(collapsed.prefix(maxChars)) + "…" : collapsed
    }

    /// Formats a `@board:` prompt token (`board:<query>` or `board:all`) into structured agent context.
    public func describeReference(_ token: String) -> String? {
        guard token.hasPrefix("board:") else { return nil }
        let query = String(token.dropFirst("board:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty || query.lowercased() == "all" {
            guard !items.isEmpty else { return "Moodboard is empty" }
            let summary = items.prefix(12).map { item -> String in
                var parts = ["[\(item.kind.rawValue)] \(item.title)"]
                if let hex = item.colorHex { parts.append(hex) }
                if let text = item.noteText, !text.isEmpty { parts.append("\"\(text.prefix(80))\"") }
                if let path = item.filePath {
                    parts.append(path)
                    if (item.kind == .shader || item.kind == .markdown || item.kind == .text),
                       let excerpt = Self.fileExcerpt(at: path, maxChars: 90) {
                        parts.append("\"\(excerpt)\"")
                    }
                }
                if !item.palette.isEmpty { parts.append("palette:\(item.palette.joined(separator: ","))") }
                return parts.joined(separator: " ")
            }
            return summary.joined(separator: " | ")
        }
        guard let item = item(matching: query) else { return nil }
        var details: [String] = ["kind=\(item.kind.rawValue)", "title=\"\(item.title)\""]
        if let hex = item.colorHex { details.append("color=\(hex)") }
        if !item.palette.isEmpty { details.append("palette=[\(item.palette.joined(separator: ", "))]") }
        if let path = item.filePath {
            details.append("file=\"\(path)\"")
            if (item.kind == .shader || item.kind == .markdown || item.kind == .text),
               let excerpt = Self.fileExcerpt(at: path) {
                details.append("excerpt=\"\(excerpt)\"")
            }
        }
        if let note = item.noteText, !note.isEmpty { details.append("note=\"\(note)\"") }
        if let g = item.groupName { details.append("group=\"\(g)\"") }
        return details.joined(separator: ", ")
    }

    /// Extracts up to `maxColors` distinct dominant RGB hex colors from an image on disk via CoreGraphics.
    public static func sampleDominantColors(fromImageAt path: String, maxColors: Int = 5) -> [String] {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        return sampleDominantColors(from: image, maxColors: maxColors)
    }

    public static func sampleDominantColors(from image: CGImage, maxColors: Int = 5) -> [String] {
        let side = 32
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        // Quantize RGB into 5-bit buckets per channel and rank by frequency.
        var bins: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = Int(bytes[i + 3])
            guard a > 16 else { continue }
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            let qr = r >> 3, qg = g >> 3, qb = b >> 3
            let key = (qr << 10) | (qg << 5) | qb
            var entry = bins[key] ?? (0, 0, 0, 0)
            entry.count += 1
            entry.sumR += r
            entry.sumG += g
            entry.sumB += b
            bins[key] = entry
        }

        let ranked = bins.values.sorted { $0.count > $1.count }
        var picked: [RGBColor] = []
        for bucket in ranked {
            let c = RGBColor(
                r: Double(bucket.sumR) / Double(bucket.count * 255),
                g: Double(bucket.sumG) / Double(bucket.count * 255),
                b: Double(bucket.sumB) / Double(bucket.count * 255)
            )
            // Keep colors perceptually distinct so near-identical pixels don't fill all 5 slots.
            let tooClose = picked.contains { prev in
                let dr = prev.r - c.r, dg = prev.g - c.g, db = prev.b - c.b
                return (dr * dr + dg * dg + db * db) < 0.025
            }
            if !tooClose {
                picked.append(c)
                if picked.count >= maxColors { break }
            }
        }
        return picked.map(\.hex)
    }
}
