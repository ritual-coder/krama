import Foundation
import Testing
@testable import KramaCore

@Test func kramaVersionParsesAndComparesSemantically() {
    let v010 = KramaVersion(string: "0.1.0")
    let v010Tag = KramaVersion(string: "v0.1.0")
    let v019 = KramaVersion(string: "0.1.9")
    let v0110 = KramaVersion(string: "0.1.10")
    let v020Beta = KramaVersion(string: "v0.2.0-beta.1")
    let v020 = KramaVersion(string: "v0.2.0")

    #expect(v010 != nil)
    #expect(v010 == v010Tag)
    #expect(v010! < v019!)
    #expect(v019! < v0110!)
    #expect(v0110! < v020Beta!)
    #expect(v020Beta! < v020!)
    #expect(KramaVersion(string: "not-a-version") == nil)
}

@Test func normalizeRepoSlugHandlesFullURLsAndSlugs() {
    #expect(KramaUpdateChecker.normalizeRepoSlug("alice/krama") == "alice/krama")
    #expect(KramaUpdateChecker.normalizeRepoSlug("https://github.com/alice/krama.git") == "alice/krama")
    #expect(KramaUpdateChecker.normalizeRepoSlug("github.com/alice/krama/") == "alice/krama")
    #expect(KramaUpdateChecker.normalizeRepoSlug("   ") == nil)
    #expect(KramaUpdateChecker.normalizeRepoSlug("only-one-segment") == nil)
}

@Test func parseGitHubReleaseSelectsArm64DMG() throws {
    let json = """
    {
      "tag_name": "v0.2.0",
      "name": "Krama 0.2.0 — Live Stage Update",
      "body": "- Faster 3D Stage\\n- New Local AI tools",
      "html_url": "https://github.com/alice/krama/releases/tag/v0.2.0",
      "published_at": "2026-12-10T10:00:00Z",
      "assets": [
        {
          "name": "Krama-0.2.0-source.tar.gz",
          "browser_download_url": "https://github.com/alice/krama/releases/download/v0.2.0/Krama-0.2.0-source.tar.gz",
          "size": 1200000
        },
        {
          "name": "Krama-0.2.0-universal.dmg",
          "browser_download_url": "https://github.com/alice/krama/releases/download/v0.2.0/Krama-0.2.0-universal.dmg",
          "size": 52000000
        },
        {
          "name": "Krama-0.2.0-arm64.dmg",
          "browser_download_url": "https://github.com/alice/krama/releases/download/v0.2.0/Krama-0.2.0-arm64.dmg",
          "size": 41000000
        }
      ]
    }
    """
    let release = try KramaUpdateChecker.parseGitHubReleaseJSON(Data(json.utf8))
    #expect(release.version == KramaVersion(major: 0, minor: 2, patch: 0))
    #expect(release.title == "Krama 0.2.0 — Live Stage Update")
    #expect(release.dmgFileName == "Krama-0.2.0-arm64.dmg")
    #expect(release.dmgDownloadURL?.absoluteString.hasSuffix("Krama-0.2.0-arm64.dmg") == true)
    #expect(release.dmgSizeBytes == 41_000_000)
    #expect(release.notes.contains("Faster 3D Stage"))
}

@Test func updateSettingsRoundTripInConfig() throws {
    let defaults = KramaConfig()
    #expect(defaults.autoCheckUpdates == true)
    #expect(defaults.autoInstallUpdates == false)
    #expect(defaults.updateRepo == "ritual-coder/krama")
    #expect(defaults.skippedUpdateVersion == "")

    var cfg = KramaConfig()
    cfg.autoCheckUpdates = false
    cfg.autoInstallUpdates = true
    cfg.updateRepo = "alice/krama"
    cfg.skippedUpdateVersion = "0.2.0"

    let parsed = try KramaConfig(toml: cfg.tomlText)
    #expect(parsed == cfg)
    #expect(throws: ConfigError.self) {
        try KramaConfig(toml: "[updates]\nauto_check = \"yes\"")
    }
}
