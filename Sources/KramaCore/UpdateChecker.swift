import Foundation

/// Semantic version (`major.minor.patch` with optional `-prerelease`) for Krama release checks.
public struct KramaVersion: Comparable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var prerelease: String?

    public init(major: Int, minor: Int, patch: Int = 0, prerelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease?.isEmpty == true ? nil : prerelease
    }

    public init?(string: String) {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        var pre: String? = nil
        if let dash = s.firstIndex(of: "-") {
            pre = String(s[s.index(after: dash)...])
            s = String(s[..<dash])
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let maj = Int(parts[0]),
              let min = Int(parts[1]),
              maj >= 0, min >= 0 else { return nil }
        let pat: Int
        if parts.count == 3 {
            guard let p = Int(parts[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }
        self.init(major: maj, minor: min, patch: pat, prerelease: pre)
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        if let pre = prerelease { return "\(base)-\(pre)" }
        return base
    }

    public static func < (lhs: KramaVersion, rhs: KramaVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (_?, nil):  return true   // prerelease < stable (e.g. 0.2.0-beta.1 < 0.2.0)
        case (nil, _?):  return false
        case (let l?, let r?):
            return l.localizedStandardCompare(r) == .orderedAscending
        }
    }
}

/// Metadata parsed from a GitHub Release response.
public struct KramaReleaseInfo: Sendable, Equatable {
    public var tagName: String
    public var version: KramaVersion
    public var title: String
    public var notes: String
    public var htmlURL: URL
    public var dmgDownloadURL: URL?
    public var dmgFileName: String?
    public var dmgSizeBytes: Int64?
    public var publishedAt: String?

    public init(tagName: String,
                version: KramaVersion,
                title: String,
                notes: String,
                htmlURL: URL,
                dmgDownloadURL: URL? = nil,
                dmgFileName: String? = nil,
                dmgSizeBytes: Int64? = nil,
                publishedAt: String? = nil) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgFileName = dmgFileName
        self.dmgSizeBytes = dmgSizeBytes
        self.publishedAt = publishedAt
    }

    public var formattedSize: String? {
        guard let bytes = dmgSizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

public enum UpdateCheckResult: Sendable, Equatable {
    case notConfigured
    case upToDate(current: KramaVersion, latest: KramaVersion)
    case updateAvailable(current: KramaVersion, release: KramaReleaseInfo)
}

public struct UpdateCheckError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Queries GitHub Releases for newer Krama builds and selects the best macOS `.dmg` asset.
public enum KramaUpdateChecker {
    /// Official Krama GitHub repository (`owner/repo`) used for release checks and `.dmg` downloads.
    public static let defaultRepo = "ritual-coder/krama"

    /// Normalizes `"https://github.com/owner/repo"`, `"owner/repo.git"`, or `"owner/repo"` → `"owner/repo"`.
    public static func normalizeRepoSlug(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
        while s.hasSuffix("/") { s.removeLast() }
        let parts = s.split(separator: "/")
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }),
              parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }) else {
            return nil
        }
        return "\(parts[0])/\(parts[1])"
    }

    private struct GitHubReleaseDTO: Decodable {
        struct AssetDTO: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int64?
        }
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let published_at: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [AssetDTO]?
    }

    /// Parses a GitHub `/releases/latest` JSON payload into a `KramaReleaseInfo`.
    public static func parseGitHubReleaseJSON(_ data: Data) throws -> KramaReleaseInfo {
        let dto: GitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        } catch {
            throw UpdateCheckError("Could not parse GitHub release response: \(error.localizedDescription)")
        }
        guard let version = KramaVersion(string: dto.tag_name) else {
            throw UpdateCheckError("Release tag '\(dto.tag_name)' is not a semantic version")
        }
        guard let htmlURL = URL(string: dto.html_url) else {
            throw UpdateCheckError("Release response has an invalid html_url")
        }

        let dmgAssets = (dto.assets ?? []).filter { $0.name.lowercased().hasSuffix(".dmg") }
        let preferredAsset =
            dmgAssets.first(where: { $0.name.lowercased().contains("arm64") || $0.name.lowercased().contains("apple-silicon") })
            ?? dmgAssets.first(where: { $0.name.lowercased().contains("universal") })
            ?? dmgAssets.first

        let downloadURL = preferredAsset.flatMap { URL(string: $0.browser_download_url) }
        let title = (dto.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Krama \(dto.tag_name)"
        let notes = (dto.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return KramaReleaseInfo(
            tagName: dto.tag_name,
            version: version,
            title: title,
            notes: notes,
            htmlURL: htmlURL,
            dmgDownloadURL: downloadURL,
            dmgFileName: preferredAsset?.name,
            dmgSizeBytes: preferredAsset?.size,
            publishedAt: dto.published_at
        )
    }

    /// Checks `https://api.github.com/repos/<owner>/<repo>/releases/latest` against `currentVersionString`.
    public static func checkLatestRelease(repo: String, currentVersionString: String) async throws -> UpdateCheckResult {
        let trimmed = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .notConfigured }
        guard let slug = normalizeRepoSlug(trimmed) else {
            throw UpdateCheckError("Invalid GitHub repository '\(trimmed)'. Use owner/repo format.")
        }
        guard let current = KramaVersion(string: currentVersionString) else {
            throw UpdateCheckError("Current version '\(currentVersionString)' is invalid")
        }
        guard let url = URL(string: "https://api.github.com/repos/\(slug)/releases/latest") else {
            throw UpdateCheckError("Could not build GitHub Releases URL for \(slug)")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Krama/\(current.description)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 {
                throw UpdateCheckError("No published releases found for \(slug)")
            }
            guard (200...299).contains(http.statusCode) else {
                throw UpdateCheckError("GitHub API returned HTTP \(http.statusCode)")
            }
        }
        let release = try parseGitHubReleaseJSON(data)
        if release.version > current {
            return .updateAvailable(current: current, release: release)
        }
        return .upToDate(current: current, latest: release.version)
    }
}
