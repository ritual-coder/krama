import Foundation

/// Engine-level master transport clock ticked once per frame so all shaders, signal nodes,
/// cue timelines, decks, and generators advance in phase-locked lockstep.
public struct MasterClock: Sendable, Equatable {
    public private(set) var seconds: Double = 0
    public private(set) var deltaSeconds: Double = 0
    public private(set) var frameIndex: Int64 = 0
    public private(set) var resetRevision: UInt64 = 0

    public var isPlaying: Bool = true
    public var speed: Double = 1.0 {
        didSet {
            let clamped = min(max(speed.isFinite ? speed : 1.0, -8.0), 8.0)
            if speed != clamped { speed = clamped }
        }
    }
    public var bpm: Double = 120.0 {
        didSet {
            let clamped = min(max(bpm.isFinite ? bpm : 120.0, 20.0), 300.0)
            if bpm != clamped { bpm = clamped }
        }
    }

    private var lastHostTime: Double?

    public init(bpm: Double = 120.0, speed: Double = 1.0, isPlaying: Bool = true) {
        self.bpm = min(max(bpm, 20.0), 300.0)
        self.speed = min(max(speed, -8.0), 8.0)
        self.isPlaying = isPlaying
    }

    public var beatsTotal: Double {
        max(0, seconds * bpm / 60.0)
    }

    public var beatPhase: Double {
        let b = beatsTotal
        return b - floor(b)
    }

    public var barPhase: Double {
        let bar = beatsTotal / 4.0
        return bar - floor(bar)
    }

    /// Advance the clock using wall host seconds (`CACurrentMediaTime()`). Caps per-tick
    /// wall delta to `0.25s` so app sleep/debugger pauses never cause huge jumps.
    @discardableResult
    public mutating func tick(hostTime: Double) -> Double {
        let rawDt = lastHostTime.map { min(max(hostTime - $0, 0), 0.25) } ?? 0
        lastHostTime = hostTime
        return step(dt: rawDt)
    }

    /// Advance the clock by a deterministic timestep `dt` in seconds.
    @discardableResult
    public mutating func step(dt: Double) -> Double {
        frameIndex += 1
        let safeDt = max(dt.isFinite ? dt : 0, 0)
        guard isPlaying else {
            deltaSeconds = 0
            return 0
        }
        let scaled = safeDt * speed
        deltaSeconds = scaled
        seconds = max(0, seconds + scaled)
        return scaled
    }

    public mutating func play() {
        isPlaying = true
    }

    public mutating func pause() {
        isPlaying = false
        deltaSeconds = 0
    }

    @discardableResult
    public mutating func toggle() -> Bool {
        if isPlaying { pause() } else { play() }
        return isPlaying
    }

    public mutating func reset() {
        seconds = 0
        deltaSeconds = 0
        frameIndex = 0
        resetRevision &+= 1
    }

    public mutating func seek(seconds target: Double) {
        seconds = target.clampedFinite(to: 0...1e9)
        deltaSeconds = 0
        resetRevision &+= 1
    }

    /// Formatted `MM:SS.t` readout (or `H:MM:SS.t` past an hour) for the toolbar transport display.
    public var formattedTime: String {
        let total = seconds.clampedFinite(to: 0...1e9)
        let whole = Int(clampingRounded: total.rounded(.down), to: 0...Int(1e9))
        let tenths = Int(clampingRounded: ((total * 10.0).rounded(.down)).truncatingRemainder(dividingBy: 10), to: 0...9)
        let secs = whole % 60
        let mins = (whole / 60) % 60
        let hours = whole / 3600
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, tenths)
        }
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}
