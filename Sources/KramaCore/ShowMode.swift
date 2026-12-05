import Foundation

/// Policy, state, `.studio.toml` show manifest parser, and watchdog evaluator for
/// Phase 6.5 Show Mode and Unattended Kiosk Watchdog Mode (`KRAMA_SPEC.md` §12.5 & §13).
public struct ShowModeState: Sendable, Equatable {
    /// Commands permitted for CLI/MCP/agent callers while Show Mode is locked down.
    /// Structural/destructive operations (`rm`, `new`, `code`, `preview`, `pipe`, `connect`,
    /// `disconnect`, `fork`, `rename`, `undo`, `redo`, `revert`, etc.) are refused.
    public static let defaultCommandAllowList: Set<String> = [
        "commands",
        "ls",
        "sel",
        "inspect",
        "probe",
        "get",
        "cue",
        "deck",
        "surface",
        "map",
        "edit",
        "macro",
        "tempo",
        "output",
        "record",
        "show-mode",
        "patches",
        "windows",
        "syphon",
        "ndi",
    ]

    public var isActive = false
    public var isKiosk = false
    public var allowList: Set<String> = ShowModeState.defaultCommandAllowList

    public init(
        isActive: Bool = false,
        isKiosk: Bool = false,
        allowList: Set<String> = ShowModeState.defaultCommandAllowList
    ) {
        self.isActive = isActive
        self.isKiosk = isKiosk
        self.allowList = allowList
    }

    /// True if `commandName` may execute under the current Show Mode state.
    public func isCommandAllowed(_ commandName: String) -> Bool {
        !isActive || allowList.contains(commandName)
    }

    /// Returns a human-readable error message when `commandName` is blocked, or nil if allowed.
    public func blockedReason(for commandName: String) -> String? {
        isCommandAllowed(commandName) ? nil : "\(commandName): blocked while Show Mode is active"
    }
}

/// Minimal `.studio.toml` show manifest consumed by `krama --show <file.studio.toml>`
/// until full workspace persistence arrives in Phase 8.1.
public struct ShowManifest: Sendable, Equatable {
    public struct CueEntry: Sendable, Equatable {
        public var name: String
        public var fade: Double
        public var deckColumn: Int?

        public init(name: String, fade: Double = 1.0, deckColumn: Int? = nil) {
            self.name = name
            self.fade = fade
            self.deckColumn = deckColumn
        }
    }

    public var name: String = "Show"
    public var pipe: String? = nil
    public var file: String? = nil
    public var fullscreenOutput: Bool = true
    public var displayIndex: Int? = nil
    public var bpm: Double? = nil
    public var theme: Theme? = nil
    public var watchdogSeconds: Double? = nil
    public var blindPreview: Bool = false
    public var startCue: Int? = nil
    public var lock: Bool = true
    public var cues: [CueEntry] = []

    public init() {}

    public init(toml: String, baseURL: URL? = nil) throws {
        let table = try TOMLSubset.parse(toml)
        let show = table["show"] ?? table[""] ?? [:]

        func resolvePath(_ raw: String) -> String {
            guard !raw.hasPrefix("/"), let baseURL else { return raw }
            return baseURL.deletingLastPathComponent().appendingPathComponent(raw).standardizedFileURL.path
        }

        if case .string(let s)? = show["name"], !s.isEmpty { name = s }
        else if let baseURL { name = baseURL.deletingPathExtension().lastPathComponent }

        if case .string(let p)? = show["pipe"], !p.trimmingCharacters(in: .whitespaces).isEmpty { pipe = p }
        if case .string(let f)? = show["file"], !f.trimmingCharacters(in: .whitespaces).isEmpty {
            file = resolvePath(f)
        }
        if case .bool(let fs)? = show["fullscreen_output"] { fullscreenOutput = fs }
        if case .bool(let fs)? = show["fullscreen"] { fullscreenOutput = fs }
        if case .bool(let l)? = show["lock"] { lock = l }
        if case .bool(let bp)? = show["blind_preview"] { blindPreview = bp }
        if case .number(let d)? = show["display"] { displayIndex = Int(finiteRounded: d, in: 0...128) ?? 0 }
        if case .number(let b)? = show["bpm"] {
            guard (20.0...300.0).contains(b) else {
                throw ConfigError(line: 0, message: "show.bpm must be between 20 and 300")
            }
            bpm = b
        }
        if case .number(let w)? = show["watchdog_seconds"] {
            guard (1.0...60.0).contains(w) else {
                throw ConfigError(line: 0, message: "show.watchdog_seconds must be between 1 and 60")
            }
            watchdogSeconds = w
        }
        if case .number(let sc)? = show["start_cue"] {
            startCue = Int(clampingRounded: sc, to: 1...10_000)
        }
        if case .string(let t)? = show["theme"] {
            guard let parsed = Theme(rawValue: t.lowercased()) else {
                throw ConfigError(line: 0, message: "unknown show.theme '\(t)'")
            }
            theme = parsed
        }

        if let deck = table["deck"] {
            if case .bool(let bp)? = deck["blind_preview"] { blindPreview = bp }
        }

        for (section, _) in TOMLSubset.sections(toml) where section.hasPrefix("cue.") || section.hasPrefix("cues.") {
            let dict = table[section] ?? [:]
            let suffix = String(section.split(separator: ".", maxSplits: 1).dropFirst().first ?? "")
            let cueName: String
            if case .string(let n)? = dict["name"], !n.isEmpty {
                cueName = n
            } else {
                cueName = suffix.isEmpty ? "Cue \(cues.count + 1)" : suffix
            }
            let fade: Double
            if case .number(let f)? = dict["fade"] { fade = max(0, f) } else { fade = 1.0 }
            let col: Int?
            if case .number(let c)? = dict["column"] { col = max(0, Int(clampingRounded: c, to: 1...10_000) - 1) } else { col = nil }
            cues.append(CueEntry(name: cueName, fade: fade, deckColumn: col))
        }
    }
}

/// Evaluates display link frame progress and output window liveness for Kiosk Watchdog Mode.
public struct KioskWatchdog: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case healthy
        case recoverOutput
        case recoverRenderStall
    }

    public let intervalSeconds: Double
    public private(set) var lastObservedFrameCount: Int = -1
    public private(set) var lastProgressTime: Double = 0
    public private(set) var outputRecoveryCount: Int = 0
    public private(set) var stallRecoveryCount: Int = 0

    public init(intervalSeconds: Double = 5.0, startTime: Double = 0) {
        self.intervalSeconds = max(1.0, intervalSeconds)
        self.lastProgressTime = startTime
    }

    public mutating func evaluate(
        now: Double,
        frameCount: Int,
        expectsOutput: Bool,
        outputActive: Bool
    ) -> Action {
        if expectsOutput && !outputActive {
            outputRecoveryCount += 1
            lastProgressTime = now
            lastObservedFrameCount = frameCount
            return .recoverOutput
        }
        if lastObservedFrameCount < 0 {
            lastObservedFrameCount = frameCount
            lastProgressTime = now
            return .healthy
        }
        if frameCount > lastObservedFrameCount {
            lastObservedFrameCount = frameCount
            lastProgressTime = now
            return .healthy
        }
        if now - lastProgressTime >= intervalSeconds {
            stallRecoveryCount += 1
            lastProgressTime = now
            return .recoverRenderStall
        }
        return .healthy
    }
}
