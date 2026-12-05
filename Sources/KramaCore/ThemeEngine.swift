import Foundation

/// Parsed Ghostty theme or config colors for Phase 8.2 theme import & live config reload.
public struct GhosttyTheme: Sendable, Equatable {
    public var name: String
    public var foreground: RGBColor
    public var background: RGBColor
    public var selection: RGBColor
    public var fontFamily: String?
    public var fontSize: Double?
    public var palette: [Int: RGBColor]

    public init(name: String, foreground: RGBColor, background: RGBColor, selection: RGBColor,
                fontFamily: String? = nil, fontSize: Double? = nil, palette: [Int: RGBColor] = [:]) {
        self.name = name
        self.foreground = foreground
        self.background = background
        self.selection = selection
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.palette = palette
    }

    public func applied(to base: KramaConfig.Terminal) -> KramaConfig.Terminal {
        var next = base
        next.foreground = foreground
        next.background = background
        next.selection = selection
        if let fontFamily, !fontFamily.isEmpty { next.fontFamily = fontFamily }
        if let fontSize, (6...96).contains(fontSize) { next.fontSize = fontSize }
        return next
    }
}

public enum GhosttyThemeEngine {
    public static func themeDirectories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".config/ghostty/themes", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Ghostty.app/Contents/Resources/ghostty/themes", isDirectory: true),
            home.appendingPathComponent("Applications/Ghostty.app/Contents/Resources/ghostty/themes", isDirectory: true),
        ]
    }

    /// Lists all theme names discovered in standard Ghostty theme directories (sorted, case-insensitive deduplicated).
    public static func availableThemes() -> [String] {
        let fm = FileManager.default
        var seen: Set<String> = []
        var names: [String] = []
        for dir in themeDirectories() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                let name = item.lastPathComponent
                let key = name.lowercased()
                if seen.insert(key).inserted {
                    names.append(name)
                }
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Resolves either a filesystem path or a Ghostty theme name from standard theme directories.
    public static func resolveThemeURL(_ pathOrName: String) -> URL? {
        let trimmed = pathOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let fm = FileManager.default
        if fm.fileExists(atPath: expanded) {
            return URL(fileURLWithPath: expanded)
        }
        for dir in themeDirectories() {
            let exact = dir.appendingPathComponent(trimmed)
            if fm.fileExists(atPath: exact.path) { return exact }
            if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
               let match = entries.first(where: { $0.lastPathComponent.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return match
            }
        }
        return nil
    }

    public static func load(_ pathOrName: String) throws -> GhosttyTheme {
        guard let url = resolveThemeURL(pathOrName) else {
            throw ConfigError(line: 0, message: "could not find Ghostty theme '\(pathOrName)'")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(text, name: url.lastPathComponent)
    }

    public static func parse(_ text: String, name: String = "Ghostty") throws -> GhosttyTheme {
        var fg: RGBColor?
        var bg: RGBColor?
        var selBg: RGBColor?
        var cursor: RGBColor?
        var fontFamily: String?
        var fontSize: Double?
        var palette: [Int: RGBColor] = [:]

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let rawVal = unquote(String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces))

            switch key {
            case "foreground":
                if let c = RGBColor(hex: rawVal) { fg = c }
            case "background":
                if let c = RGBColor(hex: rawVal) { bg = c }
            case "selection-background":
                if let c = RGBColor(hex: rawVal) { selBg = c }
            case "cursor-color":
                if let c = RGBColor(hex: rawVal) { cursor = c }
            case "font-family":
                if !rawVal.isEmpty { fontFamily = rawVal }
            case "font-size":
                if let n = Double(rawVal), (6...96).contains(n) { fontSize = n }
            case "palette":
                let parts = rawVal.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, let idx = Int(parts[0]), (0...255).contains(idx), let c = RGBColor(hex: parts[1]) {
                    palette[idx] = c
                }
            default:
                break
            }
        }

        guard fg != nil || bg != nil else {
            throw ConfigError(line: 0, message: "'\(name)' does not contain Ghostty foreground/background colors")
        }
        let resolvedBg = bg ?? RGBColor(hex: "#0E1217")!
        let resolvedFg = fg ?? (resolvedBg.isDark ? RGBColor(hex: "#E6ECF5")! : RGBColor(hex: "#181B20")!)
        let resolvedSel = selBg ?? cursor ?? palette[4] ?? palette[6] ?? resolvedFg.mixed(with: resolvedBg, 0.45)

        return GhosttyTheme(
            name: name,
            foreground: resolvedFg,
            background: resolvedBg,
            selection: resolvedSel,
            fontFamily: fontFamily,
            fontSize: fontSize,
            palette: palette
        )
    }

    private static func unquote(_ s: String) -> String {
        if s.count >= 2, ((s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'"))) {
            return String(s.dropFirst().dropLast())
        }
        return s
    }
}
