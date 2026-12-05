import Foundation

/// Undo and redo of setting changes (KRAMA_SPEC.md section 6.7: Cmd+Z, `krm undo`). A
/// Randomize, Reset or snapshot restore is one step; changes of one setting less than a
/// second apart (a slider being dragged) merge into one.
///
/// shortcut: settings only; opening and closing panes, renames and wires are not undone,
/// as undoing them needs the live pane back too, not only its record.
public struct SettingsUndo: Sendable {
    public struct Change: Sendable, Equatable {
        public var node: NodeID
        public var setting: String
        public var old: ParamValue
        public var new: ParamValue
        var time: Date
    }

    public private(set) var undoSteps: [[Change]] = []
    public private(set) var redoSteps: [[Change]] = []
    private var group: [Change]?
    public let limit: Int

    public var canUndo: Bool { !undoSteps.isEmpty }
    public var canRedo: Bool { !redoSteps.isEmpty }

    public init(limit: Int = 200) { self.limit = limit }

    /// A setting changed from `old` to `new`.
    public mutating func record(node: NodeID, setting: String, old: ParamValue, new: ParamValue, time: Date = Date()) {
        guard old != new else { return }
        let change = Change(node: node, setting: setting, old: old, new: new, time: time)
        redoSteps.removeAll()
        if group != nil { group!.append(change); return }
        if let last = undoSteps.last, last.count == 1, last[0].node == node, last[0].setting == setting,
           time.timeIntervalSince(last[0].time) < 1 {
            undoSteps[undoSteps.count - 1][0].new = new  // still dragging: one step, from its first value
            undoSteps[undoSteps.count - 1][0].time = time
            return
        }
        undoSteps.append([change])
        if undoSteps.count > limit { undoSteps.removeFirst() }
    }

    /// Changes until `endGroup` become one step.
    public mutating func beginGroup() { group = [] }
    public mutating func endGroup() {
        if let group, !group.isEmpty { undoSteps.append(group); if undoSteps.count > limit { undoSteps.removeFirst() } }
        group = nil
    }

    /// The step to undo (put each `old` back, last change first), moved to redo; nil when none.
    public mutating func undo() -> [Change]? {
        guard let step = undoSteps.popLast() else { return nil }
        redoSteps.append(step)
        return step
    }

    /// The step to redo (put each `new` back, in order), moved to undo; nil when none.
    public mutating func redo() -> [Change]? {
        guard let step = redoSteps.popLast() else { return nil }
        undoSteps.append(step)
        return step
    }

    /// Undo up to `count` recent steps at once (each step moved to redo), returning all
    /// changes in the order they should be restored (newest change first).
    public mutating func revert(steps count: Int = 1) -> [Change] {
        var out: [Change] = []
        for _ in 0..<max(1, count) {
            guard let step = undo() else { break }
            out.append(contentsOf: step.reversed())
        }
        return out
    }
}
