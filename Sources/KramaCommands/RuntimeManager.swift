import CryptoKit
import Foundation

/// Phase 10 Hermetic Runtime Manager (`KRAMA_SPEC.md` §9.4, Phase 10 item 3):
/// Manages isolated, checksum-verified `uv` (Python) and `bun` (JS/TS) runtimes under
/// `~/Library/Application Support/Krama/runtimes/` without ever modifying system Python, Node, or Homebrew.
public final class HermeticRuntimeManager: Sendable {
    public enum RuntimeKind: String, CaseIterable, Sendable, Codable {
        case uv
        case bun

        public var pinnedVersion: String {
            switch self {
            case .uv: return "0.13.15"
            case .bun: return "1.4.5"
            }
        }

        public var binaryNames: [String] {
            switch self {
            case .uv: return ["uv", "uvx"]
            case .bun: return ["bun", "bunx"]
            }
        }

        public var downloadURL: URL {
            #if arch(arm64)
            let archUV = "aarch64-apple-darwin"
            let archBun = "darwin-aarch64"
            #else
            let archUV = "x86_64-apple-darwin"
            let archBun = "darwin-x64"
            #endif
            switch self {
            case .uv:
                return URL(string: "https://github.com/astral-sh/uv/releases/download/\(pinnedVersion)/uv-\(archUV).tar.gz")!
            case .bun:
                return URL(string: "https://github.com/oven-sh/bun/releases/download/bun-v\(pinnedVersion)/bun-\(archBun).zip")!
            }
        }

        /// Official upstream checksum manifest URL used to verify downloaded archives.
        public var checksumManifestURL: URL {
            switch self {
            case .uv:
                return URL(string: "https://github.com/astral-sh/uv/releases/download/\(pinnedVersion)/sha256.sum")!
            case .bun:
                return URL(string: "https://github.com/oven-sh/bun/releases/download/bun-v\(pinnedVersion)/SHASUMS256.txt")!
            }
        }
    }

    public struct RuntimeStatus: Sendable, Codable, Equatable {
        public var kind: RuntimeKind
        public var pinnedVersion: String
        public var installed: Bool
        public var binaryPath: String?
        public var installDirectory: String
        public var sha256: String?
    }

    public enum RuntimeError: Error, LocalizedError, Equatable {
        case downloadFailed(String)
        case checksumMismatch(expected: String, actual: String)
        case extractionFailed(String)
        case binaryMissing(String)

        public var errorDescription: String? {
            switch self {
            case .downloadFailed(let m): return "runtime download failed: \(m)"
            case .checksumMismatch(let exp, let act): return "SHA-256 checksum mismatch (expected \(exp), got \(act))"
            case .extractionFailed(let m): return "runtime extraction failed: \(m)"
            case .binaryMissing(let b): return "expected binary '\(b)' missing after extraction"
            }
        }
    }

    public let rootDirectory: URL

    public init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.rootDirectory = appSupport
                .appendingPathComponent("Krama", isDirectory: true)
                .appendingPathComponent("runtimes", isDirectory: true)
        }
    }

    public func installDirectory(for kind: RuntimeKind) -> URL {
        rootDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(kind.pinnedVersion, isDirectory: true)
    }

    public func binDirectory(for kind: RuntimeKind) -> URL {
        installDirectory(for: kind).appendingPathComponent("bin", isDirectory: true)
    }

    public func binaryPath(for kind: RuntimeKind, name: String? = nil) -> URL {
        binDirectory(for: kind).appendingPathComponent(name ?? kind.rawValue)
    }

    public func isInstalled(_ kind: RuntimeKind) -> Bool {
        FileManager.default.isExecutableFile(atPath: binaryPath(for: kind).path)
    }

    public func status(for kind: RuntimeKind) -> RuntimeStatus {
        let bin = binaryPath(for: kind)
        let installed = FileManager.default.isExecutableFile(atPath: bin.path)
        let hash = installed ? (try? Self.sha256Hex(ofFile: bin)) : nil
        return RuntimeStatus(
            kind: kind,
            pinnedVersion: kind.pinnedVersion,
            installed: installed,
            binaryPath: installed ? bin.path : nil,
            installDirectory: installDirectory(for: kind).path,
            sha256: hash
        )
    }

    public func allStatuses() -> [RuntimeStatus] {
        RuntimeKind.allCases.map(status(for:))
    }

    /// Resolves `uv`, `uvx`, `bun`, `bunx` (or `npx` -> `bunx`) to Krama's hermetic binaries first,
    /// leaving other executables untouched.
    public func resolveExecutable(_ command: String) -> String {
        switch command {
        case "uv", "uvx":
            let candidate = binaryPath(for: .uv, name: command)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
        case "bun", "bunx":
            let candidate = binaryPath(for: .bun, name: command)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
        case "npx":
            let candidate = binaryPath(for: .bun, name: "bunx")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
        default:
            break
        }
        return command
    }

    /// Builds a child process environment with Krama's isolated runtime `bin/` directories prepended
    /// to `PATH` and isolated cache directories under `runtimes/cache/`.
    public func environment(merging extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let hermeticPaths = RuntimeKind.allCases.map { binDirectory(for: $0).path }
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (hermeticPaths + [existingPath]).joined(separator: ":")
        let cacheRoot = rootDirectory.appendingPathComponent("cache", isDirectory: true)
        env["UV_CACHE_DIR"] = cacheRoot.appendingPathComponent("uv", isDirectory: true).path
        env["BUN_INSTALL_CACHE_DIR"] = cacheRoot.appendingPathComponent("bun", isDirectory: true).path
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// Computes lowercase hex SHA-256 of arbitrary `Data`.
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Computes lowercase hex SHA-256 of a local file.
    public static func sha256Hex(ofFile url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return sha256Hex(of: data)
    }

    /// Verifies that `file` matches `expectedSHA256` (case-insensitive hex).
    public static func verifyChecksum(file: URL, expectedSHA256: String) throws {
        let actual = try sha256Hex(ofFile: file)
        let expected = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard actual == expected else {
            throw RuntimeError.checksumMismatch(expected: expected, actual: actual)
        }
    }

    /// Extracts a matching SHA-256 hash for `filename` from a standard `shasum` manifest text.
    public static func parseChecksum(named filename: String, fromManifest manifest: String) -> String? {
        for rawLine in manifest.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let hash = parts[0].lowercased()
            let fileToken = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "*./"))
            if fileToken == filename || fileToken.hasSuffix("/" + filename), hash.count == 64 {
                return hash
            }
        }
        return nil
    }

    /// Installs a pinned runtime into `rootDirectory` after verifying its SHA-256 checksum.
    public func install(_ kind: RuntimeKind, expectedSHA256: String? = nil) throws -> RuntimeStatus {
        let fm = FileManager.default
        let destBin = binDirectory(for: kind)
        try fm.createDirectory(at: destBin, withIntermediateDirectories: true)

        let tempDir = fm.temporaryDirectory.appendingPathComponent("krama-rt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let archiveURL = kind.downloadURL
        let archiveFile = tempDir.appendingPathComponent(archiveURL.lastPathComponent)
        let archiveData: Data
        do {
            archiveData = try Data(contentsOf: archiveURL)
        } catch {
            throw RuntimeError.downloadFailed("\(archiveURL.absoluteString): \(error.localizedDescription)")
        }
        try archiveData.write(to: archiveFile, options: .atomic)

        // Verify SHA-256 against caller-provided pin or upstream checksum manifest
        let requiredHash: String
        if let expectedSHA256, !expectedSHA256.isEmpty {
            requiredHash = expectedSHA256
        } else {
            let manifestData: Data
            do {
                manifestData = try Data(contentsOf: kind.checksumManifestURL)
            } catch {
                throw RuntimeError.downloadFailed("checksum manifest \(kind.checksumManifestURL): \(error.localizedDescription)")
            }
            let manifestText = String(decoding: manifestData, as: UTF8.self)
            guard let parsed = Self.parseChecksum(named: archiveURL.lastPathComponent, fromManifest: manifestText) else {
                throw RuntimeError.downloadFailed("checksum for \(archiveURL.lastPathComponent) not found in manifest")
            }
            requiredHash = parsed
        }
        try Self.verifyChecksum(file: archiveFile, expectedSHA256: requiredHash)

        // Extract into tempDir/unpacked
        let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        let extract = Process()
        if archiveFile.pathExtension == "zip" {
            extract.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            extract.arguments = ["-q", "-o", archiveFile.path, "-d", unpackDir.path]
        } else {
            extract.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            extract.arguments = ["-xzf", archiveFile.path, "-C", unpackDir.path]
        }
        try extract.run()
        extract.waitUntilExit()
        guard extract.terminationStatus == 0 else {
            throw RuntimeError.extractionFailed("exit code \(extract.terminationStatus)")
        }

        // Locate extracted primary binary and install into hermetic bin/
        let enumerator = fm.enumerator(at: unpackDir, includingPropertiesForKeys: nil)
        var installedAny = false
        while let fileURL = enumerator?.nextObject() as? URL {
            let fname = fileURL.lastPathComponent
            guard kind.binaryNames.contains(fname) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let target = destBin.appendingPathComponent(fname)
            try? fm.removeItem(at: target)
            try fm.copyItem(at: fileURL, to: target)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            installedAny = true
        }
        // For `bun`, also symlink `bunx -> bun` if archive only contained `bun`.
        if kind == .bun {
            let bunBin = destBin.appendingPathComponent("bun")
            let bunxBin = destBin.appendingPathComponent("bunx")
            if fm.fileExists(atPath: bunBin.path), !fm.fileExists(atPath: bunxBin.path) {
                try? fm.createSymbolicLink(at: bunxBin, withDestinationURL: bunBin)
            }
        }
        guard installedAny, isInstalled(kind) else {
            throw RuntimeError.binaryMissing(kind.rawValue)
        }
        return status(for: kind)
    }
}
