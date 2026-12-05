import Foundation

/// Condition operator for a Bus-driven cue follow trigger (ossia score / Isadora style).
public enum CueFollowOp: String, CaseIterable, Sendable, Codable, Equatable {
    case crossUp = "crossUp"
    case crossDown = "crossDown"
    case greater = ">"
    case less = "<"
    case greaterEqual = ">="
    case lessEqual = "<="

    public var label: String {
        switch self {
        case .crossUp: "Cross ↑"
        case .crossDown: "Cross ↓"
        case .greater: ">"
        case .less: "<"
        case .greaterEqual: ">="
        case .lessEqual: "<="
        }
    }

    public static func from(name: String) -> CueFollowOp? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "crossup", "up", "rise", "rising": return .crossUp
        case "crossdown", "down", "fall", "falling": return .crossDown
        case ">", "gt", "greater", "above": return .greater
        case "<", "lt", "less", "below": return .less
        case ">=", "ge", "gte", "atleast": return .greaterEqual
        case "<=", "le", "lte", "atmost": return .lessEqual
        default: return nil
        }
    }
}

/// Conditional trigger watching any Bus address (`/audio/...`, `/osc/...`, `/midi/...`, `/macro/...`, `/time/clock/...`).
public struct CueFollowTrigger: Sendable, Codable, Equatable {
    public var address: String
    public var op: CueFollowOp
    public var threshold: Double
    public var once: Bool

    public init(address: String, op: CueFollowOp = .crossUp, threshold: Double = 0.5, once: Bool = true) {
        self.address = address
        self.op = op
        self.threshold = threshold
        self.once = once
    }

    /// Evaluates whether the condition triggers given the previous sample and current sample.
    public func matches(previous: Double?, current: Double) -> Bool {
        switch op {
        case .crossUp:
            let prev = previous ?? 0.0
            return prev < threshold && current >= threshold
        case .crossDown:
            guard let prev = previous else { return false }
            return prev > threshold && current <= threshold
        case .greater:
            return current > threshold
        case .less:
            return current < threshold
        case .greaterEqual:
            return current >= threshold
        case .lessEqual:
            return current <= threshold
        }
    }
}

/// One stored show state in the cue stack with timed parameter crossfade and optional follow triggers.
public struct CueItem: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public var number: Int
    public var name: String
    public var fadeSeconds: Double
    /// Node parameter snapshots keyed by Bus address (`/node/<name>/<setting>`).
    public var targets: [String: ParamValue]
    /// Optional 0-based Show Deck column to launch when this cue runs.
    public var deckColumn: Int?
    /// Optional delay after this cue finishes fading before automatically launching the next cue.
    public var autoFollowSeconds: Double?
    /// Optional Bus condition that fires the next cue automatically when met.
    public var followTrigger: CueFollowTrigger?

    public init(
        id: UUID = UUID(),
        number: Int,
        name: String,
        fadeSeconds: Double = 1.0,
        targets: [String: ParamValue] = [:],
        deckColumn: Int? = nil,
        autoFollowSeconds: Double? = nil,
        followTrigger: CueFollowTrigger? = nil
    ) {
        self.id = id
        self.number = max(1, number)
        self.name = name
        self.fadeSeconds = max(0, fadeSeconds)
        self.targets = targets
        self.deckColumn = deckColumn
        self.autoFollowSeconds = autoFollowSeconds
        self.followTrigger = followTrigger
    }
}

/// Smooth parameter interpolation used during cue crossfades.
public enum CueInterpolation {
    public static func interpolate(from start: ParamValue, to end: ParamValue, progress rawT: Double) -> ParamValue {
        let t = min(max(rawT, 0), 1)
        switch (start, end) {
        case (.float(let a), .float(let b)):
            return .float(a + (b - a) * t)
        case (.int(let a), .int(let b)):
            return .int(Int((Double(a) + (Double(b) - Double(a)) * t).rounded()))
        case (.string(let a), .string(let b)):
            if let ca = RGBColor(hex: a), let cb = RGBColor(hex: b) {
                return .string(ca.mixed(with: cb, t).hex)
            }
            return t >= 0.5 ? end : start
        case (.bool, .bool):
            return t >= 0.5 ? end : start
        default:
            return t >= 1.0 ? end : start
        }
    }
}

/// Headless cue stack engine managing timed crossfades, cue stepping, and conditional Bus follow triggers.
public struct CueStackState: Sendable, Equatable {
    public struct ActiveTransition: Sendable, Equatable {
        public var fromValues: [String: ParamValue]
        public var toCueIndex: Int
        public var startTime: Double
        public var duration: Double
        public var progress: Double
    }

    public struct StepResult: Sendable, Equatable {
        public var updates: [String: ParamValue] = [:]
        public var firedCue: CueItem? = nil
        public var completedTransition = false
    }

    public var cues: [CueItem] = []
    public var currentIndex: Int? = nil
    public var activeTransition: ActiveTransition? = nil
    private var settledAt: Double? = nil
    private var followFiredForCue = false
    private var previousBusSamples: [String: Double] = [:]

    public init(cues: [CueItem] = []) {
        self.cues = cues
    }

    public var nextNumber: Int {
        (cues.map(\.number).max() ?? 0) + 1
    }

    public mutating func addCue(_ cue: CueItem) {
        cues.append(cue)
    }

    public mutating func removeCue(at index: Int) {
        guard cues.indices.contains(index) else { return }
        cues.remove(at: index)
        if cues.isEmpty {
            currentIndex = nil
            activeTransition = nil
            settledAt = nil
        } else {
            if let cur = currentIndex {
                if cur == index {
                    currentIndex = min(index, cues.count - 1)
                    settledAt = nil
                } else if cur > index {
                    currentIndex = cur - 1
                }
            }
            if var tr = activeTransition {
                if tr.toCueIndex == index {
                    activeTransition = nil
                } else if tr.toCueIndex > index {
                    tr.toCueIndex -= 1
                    activeTransition = tr
                }
            }
        }
    }

    /// Trigger cue at `index`, starting either an immediate cut or timed crossfade from `currentValues`.
    @discardableResult
    public mutating func go(
        index: Int,
        now: Double,
        currentValues: [String: ParamValue],
        fadeOverride: Double? = nil
    ) -> StepResult {
        guard cues.indices.contains(index) else { return StepResult() }
        let cue = cues[index]
        let duration = max(0, fadeOverride ?? cue.fadeSeconds)
        currentIndex = index
        followFiredForCue = false
        previousBusSamples.removeAll()

        if duration <= 0.001 || cue.targets.isEmpty {
            activeTransition = nil
            settledAt = now
            return StepResult(updates: cue.targets, firedCue: cue, completedTransition: true)
        }

        var startMap: [String: ParamValue] = [:]
        for (addr, targetVal) in cue.targets {
            startMap[addr] = currentValues[addr] ?? targetVal
        }
        activeTransition = ActiveTransition(
            fromValues: startMap,
            toCueIndex: index,
            startTime: now,
            duration: duration,
            progress: 0
        )
        settledAt = nil
        return StepResult(updates: [:], firedCue: cue, completedTransition: false)
    }

    /// Trigger a cue by 1-based cue number or case-insensitive name.
    @discardableResult
    public mutating func go(
        query: String,
        now: Double,
        currentValues: [String: ParamValue],
        fadeOverride: Double? = nil
    ) -> StepResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let num = Int(trimmed), let idx = cues.firstIndex(where: { $0.number == num }) {
            return go(index: idx, now: now, currentValues: currentValues, fadeOverride: fadeOverride)
        }
        if let idx = cues.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return go(index: idx, now: now, currentValues: currentValues, fadeOverride: fadeOverride)
        }
        return nil
    }

    @discardableResult
    public mutating func next(now: Double, currentValues: [String: ParamValue]) -> StepResult? {
        guard !cues.isEmpty else { return nil }
        let nextIdx: Int
        if let cur = currentIndex {
            nextIdx = (cur + 1) % cues.count
        } else {
            nextIdx = 0
        }
        return go(index: nextIdx, now: now, currentValues: currentValues)
    }

    @discardableResult
    public mutating func previous(now: Double, currentValues: [String: ParamValue]) -> StepResult? {
        guard !cues.isEmpty else { return nil }
        let prevIdx: Int
        if let cur = currentIndex {
            prevIdx = (cur - 1 + cues.count) % cues.count
        } else {
            prevIdx = cues.count - 1
        }
        return go(index: prevIdx, now: now, currentValues: currentValues)
    }

    /// Re-anchor active transition / settled timestamps when switching timebases (e.g. offline render from t = 0).
    public mutating func rebaseClock(to now: Double) {
        previousBusSamples.removeAll()
        followFiredForCue = false
        if activeTransition != nil {
            activeTransition?.startTime = now
            settledAt = nil
        } else if currentIndex != nil {
            settledAt = now
        }
    }

    /// Advance active timed crossfade and check auto-follow / conditional Bus follow triggers.
    public mutating func step(
        now: Double,
        busValue: (String) -> Double?,
        currentValues: [String: ParamValue]
    ) -> StepResult {
        var result = StepResult()

        if var transition = activeTransition, cues.indices.contains(transition.toCueIndex) {
            let cue = cues[transition.toCueIndex]
            let raw = (now - transition.startTime) / max(transition.duration, 0.0001)
            let clamped = min(max(raw, 0), 1)
            // Smoothstep curve feels musical and avoids harsh linear stops on lights/shaders.
            let eased = clamped * clamped * (3 - 2 * clamped)
            transition.progress = clamped

            for (addr, target) in cue.targets {
                let start = transition.fromValues[addr] ?? target
                result.updates[addr] = CueInterpolation.interpolate(from: start, to: target, progress: eased)
            }

            if clamped >= 1.0 {
                activeTransition = nil
                settledAt = now
                result.completedTransition = true
            } else {
                activeTransition = transition
            }
        }

        guard let cur = currentIndex, cues.indices.contains(cur), !followFiredForCue, cues.count > 1 else {
            return result
        }
        let activeCue = cues[cur]

        if activeTransition == nil, let delay = activeCue.autoFollowSeconds, let settledAt, now - settledAt >= max(0, delay) {
            followFiredForCue = true
            if let nextRes = next(now: now, currentValues: currentValues) {
                result.updates.merge(nextRes.updates) { _, new in new }
                result.firedCue = nextRes.firedCue
                result.completedTransition = nextRes.completedTransition
            }
            return result
        }

        if let trigger = activeCue.followTrigger, let currentSample = busValue(trigger.address) {
            let prev = previousBusSamples[trigger.address]
            previousBusSamples[trigger.address] = currentSample
            if trigger.matches(previous: prev, current: currentSample) {
                if trigger.once { followFiredForCue = true }
                if let nextRes = next(now: now, currentValues: currentValues) {
                    result.updates.merge(nextRes.updates) { _, new in new }
                    result.firedCue = nextRes.firedCue
                    result.completedTransition = nextRes.completedTransition
                }
            }
        }
        return result
    }
}
