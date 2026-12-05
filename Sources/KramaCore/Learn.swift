import Foundation

/// Learn (KRAMA_SPEC.md Phase 3 step 6): wait for the user to move a MIDI control or change
/// an OSC value, and say which one it was. A control that starts moving after Learn began
/// wins at once. Sources already changing in the second before (a stream such as an LFO
/// sent from another app) only win when nothing else moves and exactly one of them is
/// running, half a second in: with several streams it waits for the user to move one.
public struct Learner: Sendable {
    /// The `/node/<name>/<setting>` address the learned control will drive.
    public let target: String
    public let start: Date
    private let busy: Set<String>

    /// `changes`: when each source address last changed value, as MIDI and OSC report it.
    public init(target: String, changes: [String: Date], now: Date = Date()) {
        self.target = target
        start = now
        busy = Set(changes.filter { $0.value > now.addingTimeInterval(-1) }.keys)
    }

    /// The control to learn, or nil while there is none yet.
    public func pick(_ changes: [String: Date], now: Date = Date()) -> String? {
        let moved = changes.filter { $0.value > start }
        if let fresh = moved.filter({ !busy.contains($0.key) }).max(by: { $0.value < $1.value }) { return fresh.key }
        let streams = moved.filter { busy.contains($0.key) }
        return now.timeIntervalSince(start) >= 0.5 && streams.count == 1 ? streams.first?.key : nil
    }
}
