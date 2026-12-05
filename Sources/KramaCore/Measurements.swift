import Foundation

/// Timing samples for `krm stats` (KRAMA_SPEC.md Phase 3 "done when"): the most recent
/// `limit` of each kind, in seconds, summarised in milliseconds.
public struct Measurements: Sendable {
    public private(set) var samples: [String: [Double]] = [:]
    public let limit: Int

    public init(limit: Int = 600) { self.limit = limit }

    public mutating func add(_ kind: String, _ seconds: Double) {
        samples[kind, default: []].append(seconds)
        if samples[kind]!.count > limit { samples[kind]!.removeFirst() }
    }

    public mutating func reset() { samples = [:] }

    /// Average, 95th percentile and largest, in milliseconds, with how many samples; nil
    /// when there are none.
    public func summary(_ kind: String) -> (average: Double, p95: Double, max: Double, count: Int)? {
        guard let values = samples[kind], !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        return (values.reduce(0, +) / Double(values.count) * 1000, p95 * 1000, sorted.last! * 1000, values.count)
    }
}
