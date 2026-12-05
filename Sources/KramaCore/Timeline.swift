import Foundation

/// Interpolation curve leaving a `TimelineKeyframe` toward the next keyframe.
public enum KeyframeInterpolation: String, CaseIterable, Sendable, Codable, Equatable {
    case linear = "linear"
    case bezier = "bezier"
    case easeInOut = "ease"
    case hold = "hold"

    public var label: String {
        switch self {
        case .linear: "Linear"
        case .bezier: "Bezier"
        case .easeInOut: "Ease"
        case .hold: "Hold"
        }
    }

    public static func from(name: String) -> KeyframeInterpolation? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "linear", "lin": return .linear
        case "bezier", "cubic", "curve": return .bezier
        case "ease", "easeinout", "ease_in_out", "smooth": return .easeInOut
        case "hold", "step", "constant": return .hold
        default: return nil
        }
    }
}

/// Relative cubic Bezier tangent handle `(dt, dv)` anchored at a keyframe.
public struct BezierHandle: Sendable, Codable, Equatable {
    /// Time offset in seconds relative to the keyframe (`<= 0` for in-handle, `>= 0` for out-handle).
    public var dt: Double
    /// Value offset relative to the keyframe value.
    public var dv: Double

    public init(dt: Double, dv: Double) {
        self.dt = dt.isFinite ? dt : 0
        self.dv = dv.isFinite ? dv : 0
    }
}

/// One keyframe along a `TimelineTrack`, with Lumit-style cubic Bezier tangent handles.
public struct TimelineKeyframe: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public var time: Double
    public var value: Double
    public var interpolation: KeyframeInterpolation
    /// Incoming tangent handle (relative to `(time, value)`; `dt <= 0`).
    public var inHandle: BezierHandle
    /// Outgoing tangent handle (relative to `(time, value)`; `dt >= 0`).
    public var outHandle: BezierHandle

    public init(
        id: UUID = UUID(),
        time: Double,
        value: Double,
        interpolation: KeyframeInterpolation = .bezier,
        inHandle: BezierHandle = BezierHandle(dt: -0.35, dv: 0),
        outHandle: BezierHandle = BezierHandle(dt: 0.35, dv: 0)
    ) {
        self.id = id
        self.time = max(0, time.isFinite ? time : 0)
        self.value = value.isFinite ? value : 0
        self.interpolation = interpolation
        self.inHandle = BezierHandle(dt: min(0, inHandle.dt), dv: inHandle.dv)
        self.outHandle = BezierHandle(dt: max(0, outHandle.dt), dv: outHandle.dv)
    }
}

/// One automation lane driving any Krama Bus address (`/node/<name>/<setting>`, `/macro/<name>`, etc.).
public struct TimelineTrack: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// Target Bus address driven by this track.
    public var address: String
    public var minValue: Double
    public var maxValue: Double
    public var colorHex: String
    public var muted: Bool
    public var solo: Bool
    public var keyframes: [TimelineKeyframe]

    public init(
        id: UUID = UUID(),
        name: String,
        address: String,
        minValue: Double = 0.0,
        maxValue: Double = 1.0,
        colorHex: String = "#4DA6FF",
        muted: Bool = false,
        solo: Bool = false,
        keyframes: [TimelineKeyframe] = []
    ) {
        self.id = id
        self.name = name
        self.address = address
        let lo = minValue.isFinite ? minValue : 0.0
        let hi = maxValue.isFinite ? maxValue : 1.0
        self.minValue = min(lo, hi)
        self.maxValue = (hi > self.minValue) ? hi : self.minValue + 1.0
        self.colorHex = colorHex
        self.muted = muted
        self.solo = solo
        self.keyframes = keyframes.sorted { $0.time < $1.time }
    }

    public mutating func upsertKeyframe(_ key: TimelineKeyframe, mergeTolerance: Double = 0.02) {
        if let idx = keyframes.firstIndex(where: { $0.id == key.id }) {
            keyframes[idx] = key
        } else if let near = keyframes.firstIndex(where: { abs($0.time - key.time) <= mergeTolerance }) {
            var updated = key
            updated = TimelineKeyframe(
                id: keyframes[near].id,
                time: key.time,
                value: key.value,
                interpolation: key.interpolation,
                inHandle: key.inHandle,
                outHandle: key.outHandle
            )
            keyframes[near] = updated
        } else {
            keyframes.append(key)
        }
        keyframes.sort { $0.time < $1.time }
    }

    public mutating func removeKeyframe(id: UUID) {
        keyframes.removeAll { $0.id == id }
    }

    /// Simplifies dense recorded gesture points with Ramer-Douglas-Peucker thinning and fits
    /// overshoot-free monotonic cubic Bezier handles (Fritsch-Carlson) so live takes become
    /// clean, editable automation curves.
    ///
    /// When `onlyIDs` is non-nil, only the selected keyframes in `onlyIDs` are simplified and
    /// smoothed; all unselected keyframes on the track remain untouched.
    public mutating func simplifyAndFitBezier(
        onlyIDs: Set<UUID>? = nil,
        epsilonNormalized: Double = 0.022
    ) {
        keyframes.sort { $0.time < $1.time }
        let eps = max(1e-4, epsilonNormalized.isFinite ? epsilonNormalized : 0.022)
        let vSpan = max(1e-6, maxValue - minValue)

        let targetKeys: [TimelineKeyframe]
        let untouchedKeys: [TimelineKeyframe]
        if let onlyIDs {
            targetKeys = keyframes.filter { onlyIDs.contains($0.id) }
            untouchedKeys = keyframes.filter { !onlyIDs.contains($0.id) }
        } else {
            targetKeys = keyframes
            untouchedKeys = []
        }
        guard targetKeys.count >= 2 else { return }

        let tStart = targetKeys.first!.time
        let tSpan = max(1e-6, targetKeys.last!.time - tStart)

        let kept: [TimelineKeyframe]
        if targetKeys.count <= 2 {
            kept = targetKeys
        } else {
            // Iterative Ramer-Douglas-Peucker in normalized (time, value) space
            var keepMask = Array(repeating: false, count: targetKeys.count)
            keepMask[0] = true
            keepMask[targetKeys.count - 1] = true
            var stack: [(Int, Int)] = [(0, targetKeys.count - 1)]

            while let (startIdx, endIdx) = stack.popLast() {
                guard endIdx > startIdx + 1 else { continue }
                let x0 = (targetKeys[startIdx].time - tStart) / tSpan
                let y0 = (targetKeys[startIdx].value - minValue) / vSpan
                let x1 = (targetKeys[endIdx].time - tStart) / tSpan
                let y1 = (targetKeys[endIdx].value - minValue) / vSpan
                let dx = x1 - x0
                let dy = y1 - y0
                let segLen = hypot(dx, dy)

                var maxDist = -1.0
                var splitIdx = startIdx
                for i in (startIdx + 1)..<endIdx {
                    let px = (targetKeys[i].time - tStart) / tSpan
                    let py = (targetKeys[i].value - minValue) / vSpan
                    let dist: Double
                    if segLen < 1e-12 {
                        dist = hypot(px - x0, py - y0)
                    } else {
                        dist = abs(dy * px - dx * py + x1 * y0 - y1 * x0) / segLen
                    }
                    if dist > maxDist {
                        maxDist = dist
                        splitIdx = i
                    }
                }
                if maxDist > eps {
                    keepMask[splitIdx] = true
                    stack.append((startIdx, splitIdx))
                    stack.append((splitIdx, endIdx))
                }
            }
            kept = targetKeys.enumerated().compactMap { keepMask[$0.offset] ? $0.element : nil }
        }

        // Fit smooth, monotonic Fritsch-Carlson cubic Bezier tangents
        let n = kept.count
        var slopes = Array(repeating: 0.0, count: n)
        if n == 2 {
            let dt = max(1e-6, kept[1].time - kept[0].time)
            let s = (kept[1].value - kept[0].value) / dt
            slopes[0] = s
            slopes[1] = s
        } else {
            var secants = Array(repeating: 0.0, count: n - 1)
            for i in 0..<(n - 1) {
                let dt = max(1e-6, kept[i + 1].time - kept[i].time)
                secants[i] = (kept[i + 1].value - kept[i].value) / dt
            }
            slopes[0] = secants[0]
            slopes[n - 1] = secants[n - 2]
            for i in 1..<(n - 1) {
                let mPrev = secants[i - 1]
                let mNext = secants[i]
                if mPrev * mNext <= 0 {
                    slopes[i] = 0
                } else {
                    let avg = 0.5 * (mPrev + mNext)
                    let limit = 3.0 * min(abs(mPrev), abs(mNext))
                    slopes[i] = max(-limit, min(limit, avg))
                }
            }
        }

        var fitted: [TimelineKeyframe] = []
        fitted.reserveCapacity(n)
        for i in 0..<n {
            let k = kept[i]
            let dtPrev = i > 0 ? max(1e-6, k.time - kept[i - 1].time) : 0.35
            let dtNext = i + 1 < n ? max(1e-6, kept[i + 1].time - k.time) : 0.35
            let inDT = -dtPrev / 3.0
            let outDT = dtNext / 3.0
            let inH = BezierHandle(dt: inDT, dv: slopes[i] * inDT)
            let outH = BezierHandle(dt: outDT, dv: slopes[i] * outDT)
            fitted.append(TimelineKeyframe(
                id: k.id,
                time: k.time,
                value: k.value,
                interpolation: .bezier,
                inHandle: inH,
                outHandle: outH
            ))
        }
        keyframes = (untouchedKeys + fitted).sorted { $0.time < $1.time }
    }

    /// Evaluates the track's curve at `time` (seconds), returning `nil` if the track has no keyframes.
    public func evaluate(at time: Double) -> Double? {
        guard !keyframes.isEmpty else { return nil }
        let t = max(0, time.isFinite ? time : 0)
        if keyframes.count == 1 || t <= keyframes[0].time {
            return keyframes[0].value
        }
        if t >= keyframes[keyframes.count - 1].time {
            return keyframes[keyframes.count - 1].value
        }
        // Binary search for segment [k0, k1] containing `t`
        var lo = 0
        var hi = keyframes.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) >> 1
            if keyframes[mid].time <= t { lo = mid } else { hi = mid }
        }
        let k0 = keyframes[lo]
        let k1 = keyframes[lo + 1]
        let span = k1.time - k0.time
        guard span > 1e-9 else { return k1.value }

        switch k0.interpolation {
        case .hold:
            return k0.value
        case .linear:
            let u = (t - k0.time) / span
            return k0.value + (k1.value - k0.value) * u
        case .easeInOut:
            let u = (t - k0.time) / span
            let s = u * u * (3.0 - 2.0 * u)
            return k0.value + (k1.value - k0.value) * s
        case .bezier:
            return Self.evaluateCubicBezier(time: t, from: k0, to: k1)
        }
    }

    /// Evaluates a 1D-parameterized cubic Bezier segment `(t(u), v(u))` at target `time`
    /// by clamping control-point times to `[k0.time, k1.time]` (guaranteeing monotonicity)
    /// and solving `t(u) = time` with Newton-Raphson + bisection fallback.
    public static func evaluateCubicBezier(time: Double, from k0: TimelineKeyframe, to k1: TimelineKeyframe) -> Double {
        let t0 = k0.time
        let t3 = k1.time
        let span = t3 - t0
        guard span > 1e-9 else { return k1.value }

        // Clamp handle X into [t0, t3] so t(u) is strictly monotonic and single-valued.
        let t1 = min(t3, max(t0, t0 + max(0, k0.outHandle.dt)))
        let t2 = min(t3, max(t0, t3 + min(0, k1.inHandle.dt)))
        let v0 = k0.value
        let v1 = k0.value + k0.outHandle.dv
        let v2 = k1.value + k1.inHandle.dv
        let v3 = k1.value

        func evalT(_ u: Double) -> Double {
            let m = 1.0 - u
            return m * m * m * t0 + 3.0 * m * m * u * t1 + 3.0 * m * u * u * t2 + u * u * u * t3
        }
        func evalDT(_ u: Double) -> Double {
            let m = 1.0 - u
            return 3.0 * m * m * (t1 - t0) + 6.0 * m * u * (t2 - t1) + 3.0 * u * u * (t3 - t2)
        }
        func evalV(_ u: Double) -> Double {
            let m = 1.0 - u
            return m * m * m * v0 + 3.0 * m * m * u * v1 + 3.0 * m * u * u * v2 + u * u * u * v3
        }

        var u = min(max((time - t0) / span, 0.0), 1.0)
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<8 {
            let err = evalT(u) - time
            if abs(err) < 1e-6 { break }
            if err < 0 { lo = u } else { hi = u }
            let d = evalDT(u)
            if abs(d) > 1e-7 {
                let next = u - err / d
                if next > lo && next < hi {
                    u = next
                    continue
                }
            }
            u = 0.5 * (lo + hi)
        }
        return evalV(u)
    }
}

/// Action taken when the timeline playhead reaches a `TimelineTriggerMarker`.
public enum TimelineTriggerAction: Sendable, Codable, Equatable {
    /// Pause the playhead at `marker.time` until the Bus condition matches (or manual Continue / timeout).
    case waitUntilMet
    /// Jump playhead to `targetSeconds` if the Bus condition is met upon crossing `marker.time`.
    case jumpTo(Double)

    public var label: String {
        switch self {
        case .waitUntilMet: "Wait for Bus"
        case .jumpTo(let t): String(format: "Jump → %.1fs", t)
        }
    }
}

/// Interactive / conditional Bus trigger gate placed at a point on the timeline (ossia score style).
public struct TimelineTriggerMarker: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var time: Double
    public var condition: CueFollowTrigger
    public var action: TimelineTriggerAction
    /// Optional fallback timeout (seconds) while waiting before automatically continuing.
    public var timeoutSeconds: Double?
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        name: String = "Wait",
        time: Double,
        condition: CueFollowTrigger,
        action: TimelineTriggerAction = .waitUntilMet,
        timeoutSeconds: Double? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.time = max(0, time.isFinite ? time : 0)
        self.condition = condition
        self.action = action
        self.timeoutSeconds = timeoutSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.enabled = enabled
    }
}

/// How live recorded parameter gestures merge into existing Timeline tracks (`KRAMA_SPEC.md` Phase 11.6).
public enum TimelineRecordMode: String, CaseIterable, Sendable, Codable, Equatable {
    case overdub
    case replace

    public var label: String {
        switch self {
        case .overdub: "Overdub"
        case .replace: "Replace"
        }
    }

    public static func from(name: String) -> TimelineRecordMode? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "overdub", "merge", "add": return .overdub
        case "replace", "overwrite", "latch": return .replace
        default: return nil
        }
    }
}

/// Complete live Timeline state: multi-track Bezier keyframe lanes + conditional Bus trigger gates + gesture recording.
public struct TimelineState: Sendable, Codable, Equatable {
    public var duration: Double
    public var playhead: Double
    public var isPlaying: Bool
    public var loop: Bool
    public var speed: Double
    public var tracks: [TimelineTrack]
    public var triggers: [TimelineTriggerMarker]
    /// Non-nil while the playhead is interactively paused at a `.waitUntilMet` Bus trigger.
    public var waitingTriggerID: UUID?
    public var waitingElapsed: Double
    /// Previous bus samples for rising/falling edge detection on trigger gates.
    public var lastBusSamples: [String: Double]
    /// Live performance gesture recording state (Phase 11.6).
    public var isRecording: Bool
    public var recordMode: TimelineRecordMode
    /// Optional explicit track arming; empty means auto-record any moved parameter.
    public var armedTracks: Set<UUID>
    /// Snapshot of tracks taken right before recording began, enabling one-click "Undo Take".
    public var preRecordTracks: [TimelineTrack]?
    /// Track IDs that received recorded samples during the active take (for RDP Bezier simplification).
    public var activeTakeTrackIDs: Set<UUID>
    /// Last playhead time written per track during the active take (used for `.replace` punch-out & throttling).
    public var activeTakeLastTime: [UUID: Double]
    /// Total samples captured in the current/most recent recording take.
    public var activeTakeSampleCount: Int

    enum CodingKeys: String, CodingKey {
        case duration, playhead, isPlaying, loop, speed, tracks, triggers
        case waitingTriggerID, waitingElapsed, lastBusSamples
        case recordMode, armedTracks
    }

    public struct StepResult: Sendable, Equatable {
        /// Evaluated values keyed by target Bus address (`/node/<name>/<setting>`, `/macro/<name>`, etc.).
        public var busUpdates: [String: Double] = [:]
        /// Evaluated values keyed by track name (for `/timeline/<name>` bus reads).
        public var trackValues: [String: Double] = [:]
        /// Triggers that fired during this step.
        public var firedTriggers: [TimelineTriggerMarker] = []
        /// True when the playhead entered or exited a waiting state.
        public var waitStateChanged: Bool = false
        /// True when a live recording session automatically finished (e.g. non-looping end of timeline).
        public var recordingFinished: Bool = false
    }

    public init(
        duration: Double = 32.0,
        playhead: Double = 0.0,
        isPlaying: Bool = false,
        loop: Bool = true,
        speed: Double = 1.0,
        tracks: [TimelineTrack] = [],
        triggers: [TimelineTriggerMarker] = [],
        recordMode: TimelineRecordMode = .overdub,
        armedTracks: Set<UUID> = []
    ) {
        self.duration = max(1.0, duration.isFinite ? duration : 32.0)
        self.playhead = min(max(0, playhead.isFinite ? playhead : 0), self.duration)
        self.isPlaying = isPlaying
        self.loop = loop
        self.speed = min(max(speed.isFinite ? speed : 1.0, 0.05), 8.0)
        self.tracks = tracks
        self.triggers = triggers.sorted { $0.time < $1.time }
        self.waitingTriggerID = nil
        self.waitingElapsed = 0
        self.lastBusSamples = [:]
        self.isRecording = false
        self.recordMode = recordMode
        self.armedTracks = armedTracks
        self.preRecordTracks = nil
        self.activeTakeTrackIDs = []
        self.activeTakeLastTime = [:]
        self.activeTakeSampleCount = 0
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let dur = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 32.0
        self.duration = max(1.0, dur.isFinite ? dur : 32.0)
        let ph = try c.decodeIfPresent(Double.self, forKey: .playhead) ?? 0.0
        self.playhead = min(max(0, ph.isFinite ? ph : 0), self.duration)
        self.isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
        self.loop = try c.decodeIfPresent(Bool.self, forKey: .loop) ?? true
        let spd = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1.0
        self.speed = min(max(spd.isFinite ? spd : 1.0, 0.05), 8.0)
        self.tracks = try c.decodeIfPresent([TimelineTrack].self, forKey: .tracks) ?? []
        self.triggers = (try c.decodeIfPresent([TimelineTriggerMarker].self, forKey: .triggers) ?? []).sorted { $0.time < $1.time }
        self.waitingTriggerID = try c.decodeIfPresent(UUID.self, forKey: .waitingTriggerID)
        self.waitingElapsed = try c.decodeIfPresent(Double.self, forKey: .waitingElapsed) ?? 0
        self.lastBusSamples = try c.decodeIfPresent([String: Double].self, forKey: .lastBusSamples) ?? [:]
        self.recordMode = try c.decodeIfPresent(TimelineRecordMode.self, forKey: .recordMode) ?? .overdub
        self.armedTracks = try c.decodeIfPresent(Set<UUID>.self, forKey: .armedTracks) ?? []
        self.isRecording = false
        self.preRecordTracks = nil
        self.activeTakeTrackIDs = []
        self.activeTakeLastTime = [:]
        self.activeTakeSampleCount = 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(duration, forKey: .duration)
        try c.encode(playhead, forKey: .playhead)
        try c.encode(isPlaying, forKey: .isPlaying)
        try c.encode(loop, forKey: .loop)
        try c.encode(speed, forKey: .speed)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(triggers, forKey: .triggers)
        try c.encodeIfPresent(waitingTriggerID, forKey: .waitingTriggerID)
        try c.encode(waitingElapsed, forKey: .waitingElapsed)
        try c.encode(lastBusSamples, forKey: .lastBusSamples)
        try c.encode(recordMode, forKey: .recordMode)
        try c.encode(armedTracks, forKey: .armedTracks)
    }

    public var canUndoRecordingTake: Bool { preRecordTracks != nil && !isRecording }

    public mutating func toggleArm(trackID: UUID) {
        if armedTracks.contains(trackID) {
            armedTracks.remove(trackID)
        } else {
            armedTracks.insert(trackID)
        }
    }

    /// Starts live performance gesture recording (and starts playback by default).
    public mutating func startRecording(startPlayback: Bool = true) {
        guard !isRecording else { return }
        preRecordTracks = tracks
        activeTakeTrackIDs.removeAll()
        activeTakeLastTime.removeAll()
        activeTakeSampleCount = 0
        isRecording = true
        if startPlayback {
            isPlaying = true
        }
    }

    /// Stops live gesture recording and optionally simplifies all recorded lanes into smooth Bezier curves.
    @discardableResult
    public mutating func stopRecording(simplify: Bool = true, epsilonNormalized: Double = 0.022) -> Int {
        guard isRecording else { return 0 }
        isRecording = false
        let touched = activeTakeTrackIDs
        activeTakeLastTime.removeAll()
        if simplify {
            for idx in tracks.indices where touched.contains(tracks[idx].id) {
                tracks[idx].simplifyAndFitBezier(epsilonNormalized: epsilonNormalized)
            }
        }
        return touched.count
    }

    /// Reverts the tracks back to their state immediately before the last recorded take.
    @discardableResult
    public mutating func undoLastRecordingTake() -> Bool {
        guard let prior = preRecordTracks else { return false }
        isRecording = false
        tracks = prior
        preRecordTracks = nil
        activeTakeTrackIDs.removeAll()
        activeTakeLastTime.removeAll()
        activeTakeSampleCount = 0
        return true
    }

    /// Captures a live parameter value at the current playhead (or explicit `time`) during recording.
    /// Returns `true` if a sample was recorded.
    @discardableResult
    public mutating func recordSample(
        address: String,
        name: String? = nil,
        value: Double,
        minValue: Double = 0.0,
        maxValue: Double = 1.0,
        at explicitTime: Double? = nil,
        minInterval: Double = 0.045
    ) -> Bool {
        guard isRecording, !address.isEmpty, value.isFinite else { return false }
        let t = min(max(0, (explicitTime ?? playhead).isFinite ? (explicitTime ?? playhead) : playhead), duration)

        let trackIndex: Int
        if let existing = tracks.firstIndex(where: { $0.address == address }) {
            let tid = tracks[existing].id
            if !armedTracks.isEmpty && !armedTracks.contains(tid) {
                return false
            }
            trackIndex = existing
            if value < tracks[trackIndex].minValue { tracks[trackIndex].minValue = value }
            if value > tracks[trackIndex].maxValue { tracks[trackIndex].maxValue = value }
        } else {
            // If specific tracks are armed, don't auto-create tracks for unarmed parameters.
            guard armedTracks.isEmpty else { return false }
            let lo = min(minValue.isFinite ? minValue : 0.0, value)
            let hi = max(maxValue.isFinite ? maxValue : 1.0, value)
            _ = addTrack(name: name, address: address, minValue: lo, maxValue: hi > lo ? hi : lo + 1.0)
            trackIndex = tracks.count - 1
        }

        let tid = tracks[trackIndex].id
        let spanV = max(1e-6, tracks[trackIndex].maxValue - tracks[trackIndex].minValue)

        // In Replace mode, punch out existing keyframes between the previous sample time and `t`
        if recordMode == .replace, let prevT = activeTakeLastTime[tid], t > prevT {
            tracks[trackIndex].keyframes.removeAll { $0.time > prevT + 1e-4 && $0.time <= t + 1e-4 }
        }

        // Throttle redundant samples while moving slowly, while always keeping sharp jumps
        if let prevT = activeTakeLastTime[tid], abs(t - prevT) < minInterval {
            if let lastAtPrev = tracks[trackIndex].keyframes.firstIndex(where: { abs($0.time - prevT) <= 0.015 }) {
                if abs(tracks[trackIndex].keyframes[lastAtPrev].value - value) / spanV < 0.02 {
                    tracks[trackIndex].keyframes[lastAtPrev].value = value
                    return true
                }
            }
        }

        tracks[trackIndex].upsertKeyframe(
            TimelineKeyframe(time: t, value: value, interpolation: .linear),
            mergeTolerance: 0.012
        )
        activeTakeTrackIDs.insert(tid)
        activeTakeLastTime[tid] = t
        activeTakeSampleCount += 1
        return true
    }

    public var activeWaitingTrigger: TimelineTriggerMarker? {
        guard let wid = waitingTriggerID else { return nil }
        return triggers.first { $0.id == wid }
    }

    @discardableResult
    public mutating func addTrack(
        name: String? = nil,
        address: String,
        minValue: Double = 0.0,
        maxValue: Double = 1.0,
        colorHex: String? = nil
    ) -> TimelineTrack {
        let palette = ["#4DA6FF", "#38D9A9", "#FF922B", "#DA77F2", "#FFD43B", "#FF6B6B"]
        let color = colorHex ?? palette[tracks.count % palette.count]
        let label = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? name!
            : address.split(separator: "/").suffix(2).joined(separator: ".")
        let track = TimelineTrack(
            name: label.isEmpty ? "Track \(tracks.count + 1)" : label,
            address: address,
            minValue: minValue,
            maxValue: maxValue,
            colorHex: color
        )
        tracks.append(track)
        return track
    }

    public mutating func removeTrack(id: UUID) {
        tracks.removeAll { $0.id == id }
        armedTracks.remove(id)
        activeTakeTrackIDs.remove(id)
        activeTakeLastTime.removeValue(forKey: id)
    }

    @discardableResult
    public mutating func addTrigger(_ marker: TimelineTriggerMarker) -> TimelineTriggerMarker {
        triggers.append(marker)
        triggers.sort { $0.time < $1.time }
        return marker
    }

    public mutating func removeTrigger(id: UUID) {
        triggers.removeAll { $0.id == id }
        if waitingTriggerID == id {
            waitingTriggerID = nil
            waitingElapsed = 0
        }
    }

    public mutating func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        playhead = min(max(0, seconds), duration)
        waitingTriggerID = nil
        waitingElapsed = 0
    }

    public mutating func jumpToStart() {
        seek(to: 0)
    }

    public mutating func jumpToEnd() {
        seek(to: duration)
    }

    /// Stops playback in place without moving the playhead (and finalizes any active recording take).
    public mutating func stop() {
        if isRecording {
            _ = stopRecording(simplify: true)
        }
        isPlaying = false
        waitingTriggerID = nil
        waitingElapsed = 0
        lastBusSamples.removeAll()
    }

    /// Removes any track or Bus trigger gate tied to a deleted node (`nodeName`),
    /// including `/node/<name>/...`, `/audio/<name>/...`, `/sig/<name>/...`,
    /// `/vision/track/<name>/...`, and `/web/<name>/...`.
    @discardableResult
    public mutating func removeNode(_ nodeName: String) -> Bool {
        guard !nodeName.isEmpty else { return false }
        let beforeTracks = tracks.count
        let beforeTriggers = triggers.count
        let removedTrackIDs = Set(tracks.filter { Self.address($0.address, referencesNode: nodeName) }.map(\.id))
        if !removedTrackIDs.isEmpty {
            tracks.removeAll { removedTrackIDs.contains($0.id) }
            armedTracks.subtract(removedTrackIDs)
            activeTakeTrackIDs.subtract(removedTrackIDs)
            for rid in removedTrackIDs { activeTakeLastTime.removeValue(forKey: rid) }
        }
        let removedTriggerIDs = Set(triggers.filter { Self.address($0.condition.address, referencesNode: nodeName) }.map(\.id))
        if !removedTriggerIDs.isEmpty {
            triggers.removeAll { removedTriggerIDs.contains($0.id) }
            if let wid = waitingTriggerID, removedTriggerIDs.contains(wid) {
                waitingTriggerID = nil
                waitingElapsed = 0
            }
        }
        return tracks.count != beforeTracks || triggers.count != beforeTriggers
    }

    public static func address(_ address: String, referencesNode nodeName: String) -> Bool {
        if let (name, _) = Bus.nodeParts(address), name == nodeName {
            return true
        }
        let parts = address.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return false }
        switch parts[0] {
        case "audio", "sig", "web":
            return parts[1] == nodeName
        case "vision":
            return parts.count >= 3 && parts[1] == "track" && parts[2] == nodeName
        default:
            return false
        }
    }

    /// Manually releases an active `.waitUntilMet` Bus trigger so playback resumes immediately.
    @discardableResult
    public mutating func releaseWait() -> TimelineTriggerMarker? {
        guard let wid = waitingTriggerID,
              let marker = triggers.first(where: { $0.id == wid }) else {
            waitingTriggerID = nil
            waitingElapsed = 0
            return nil
        }
        waitingTriggerID = nil
        waitingElapsed = 0
        playhead = min(duration, marker.time + 1e-4)
        return marker
    }

    /// Evaluates all audible (unmuted / soloed) tracks at the current playhead without advancing time.
    public func evaluateCurrentTracks() -> (busUpdates: [String: Double], trackValues: [String: Double]) {
        let anySolo = tracks.contains { $0.solo }
        var busOut: [String: Double] = [:]
        var namedOut: [String: Double] = [:]
        for track in tracks {
            if track.muted { continue }
            if anySolo && !track.solo { continue }
            guard let val = track.evaluate(at: playhead) else { continue }
            if !track.address.isEmpty {
                busOut[track.address] = val
            }
            namedOut[track.name] = val
        }
        return (busOut, namedOut)
    }

    /// Advances the timeline by `dt` seconds, enforcing conditional/interactive Bus trigger gates
    /// and returning evaluated track values for this frame.
    public mutating func step(dt rawDT: Double, busValue: (String) -> Double?) -> StepResult {
        var result = StepResult()
        let dt = (rawDT.isFinite && rawDT > 0) ? min(rawDT, 0.25) : 0.0

        // Sample all enabled trigger addresses once so edge-triggered conditions (`crossUp`/`crossDown`)
        // always have fresh previous/current samples.
        var currentSamples: [String: Double] = [:]
        for trig in triggers where trig.enabled {
            if currentSamples[trig.condition.address] == nil, let v = busValue(trig.condition.address), v.isFinite {
                currentSamples[trig.condition.address] = v
            }
        }

        if isPlaying {
            // 1. Check if currently paused on an interactive `.waitUntilMet` Bus trigger
            if let wid = waitingTriggerID {
                if let marker = triggers.first(where: { $0.id == wid && $0.enabled }) {
                    waitingElapsed += dt
                    let prev = lastBusSamples[marker.condition.address]
                    let cur = currentSamples[marker.condition.address]
                    let conditionMet = cur.map { marker.condition.matches(previous: prev, current: $0) } ?? false
                    let timedOut = marker.timeoutSeconds.map { waitingElapsed >= $0 } ?? false
                    if conditionMet || timedOut {
                        waitingTriggerID = nil
                        waitingElapsed = 0
                        playhead = min(duration, marker.time + max(dt * speed, 1e-4))
                        result.firedTriggers.append(marker)
                        result.waitStateChanged = true
                    }
                } else {
                    waitingTriggerID = nil
                    waitingElapsed = 0
                    result.waitStateChanged = true
                }
            } else if dt > 0 {
                // 2. Advance playhead and test any trigger gates crossed in (prevTime, nextTime]
                let prevTime = playhead
                let nextTime = prevTime + dt * speed
                let crossed = triggers
                    .filter { $0.enabled && $0.time > prevTime && $0.time <= nextTime }
                    .sorted { $0.time < $1.time }

                var handledGate = false
                for marker in crossed {
                    let prev = lastBusSamples[marker.condition.address]
                    let cur = currentSamples[marker.condition.address]
                    let conditionMet = cur.map { marker.condition.matches(previous: prev, current: $0) } ?? false
                    switch marker.action {
                    case .waitUntilMet:
                        if conditionMet {
                            // Condition already satisfied at arrival — fire immediately without pausing
                            result.firedTriggers.append(marker)
                        } else {
                            playhead = marker.time
                            waitingTriggerID = marker.id
                            waitingElapsed = 0
                            result.waitStateChanged = true
                            handledGate = true
                        }
                    case .jumpTo(let dest):
                        if conditionMet {
                            playhead = min(max(0, dest), duration)
                            result.firedTriggers.append(marker)
                            handledGate = true
                        }
                    }
                    if handledGate { break }
                }

                if !handledGate {
                    if nextTime >= duration {
                        if loop {
                            playhead = nextTime.truncatingRemainder(dividingBy: max(1e-4, duration))
                            // Reset per-track replace punch cursors on loop wrap so a new loop pass doesn't erase backwards
                            activeTakeLastTime.removeAll()
                        } else {
                            playhead = duration
                            isPlaying = false
                            if isRecording {
                                _ = stopRecording(simplify: true)
                                result.recordingFinished = true
                            }
                        }
                    } else {
                        playhead = nextTime
                    }
                }
            }
        }

        // Persist samples for next frame's edge detection
        for (addr, val) in currentSamples {
            lastBusSamples[addr] = val
        }

        let eval = evaluateCurrentTracks()
        result.busUpdates = eval.busUpdates
        result.trackValues = eval.trackValues
        return result
    }
}
