import Foundation

/// Tempo from taps (the TAP button): the average gap between the last few taps. A pause of
/// more than two seconds starts a new count, so an old tap does not drag the tempo down.
public struct TapTempo: Sendable {
    private var taps: [TimeInterval] = []

    public init() {}

    /// Record a tap at `time` (seconds); the tempo in beats a minute once there are two taps.
    public mutating func tap(at time: TimeInterval) -> Double? {
        if let last = taps.last, time - last > 2 || time <= last { taps.removeAll() }
        taps.append(time)
        taps = Array(taps.suffix(5))  // the last four gaps
        guard taps.count >= 2, let first = taps.first, let last = taps.last else { return nil }
        let gap = (last - first) / Double(taps.count - 1)
        return min(max(60 / gap, 20), 300)
    }
}
