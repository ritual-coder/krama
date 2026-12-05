import Foundation
import Testing
@testable import KramaCore

@Test func settingsUndoGroupsMergesAndRedoes() throws {
    var undo = SettingsUndo()
    let a = NodeID(), t0 = Date(timeIntervalSince1970: 1000)
    // A slider dragged: three changes within a second are one step, from the first value.
    undo.record(node: a, setting: "x", old: .float(0), new: .float(1), time: t0)
    undo.record(node: a, setting: "x", old: .float(1), new: .float(2), time: t0.addingTimeInterval(0.3))
    undo.record(node: a, setting: "x", old: .float(2), new: .float(3), time: t0.addingTimeInterval(0.6))
    // A Randomize of two settings: one step.
    undo.beginGroup()
    undo.record(node: a, setting: "x", old: .float(3), new: .float(9), time: t0.addingTimeInterval(5))
    undo.record(node: a, setting: "y", old: .bool(false), new: .bool(true), time: t0.addingTimeInterval(5))
    undo.endGroup()
    undo.record(node: a, setting: "y", old: .bool(true), new: .bool(true), time: t0.addingTimeInterval(9))  // no change: nothing
    #expect(undo.undoSteps.count == 2)

    let step1 = undo.undo()
    let randomize = try #require(step1)
    #expect(randomize.map(\.setting) == ["x", "y"] && randomize[0].old == .float(3))
    let step2 = undo.undo()
    let drag = try #require(step2)
    #expect(drag.count == 1 && drag[0].old == .float(0) && drag[0].new == .float(3))
    let none = undo.undo()
    #expect(none == nil)
    let redone = undo.redo()
    #expect(redone?.first?.new == .float(3))
    undo.record(node: a, setting: "z", old: .float(0), new: .float(1), time: t0.addingTimeInterval(20))
    let after = undo.redo()
    #expect(after == nil)  // a new change ends what could be redone

    var multi = SettingsUndo()
    multi.record(node: a, setting: "x", old: .float(0), new: .float(1), time: t0)
    multi.record(node: a, setting: "x", old: .float(1), new: .float(2), time: t0.addingTimeInterval(2))
    let reverted = multi.revert(steps: 2)
    #expect(reverted.count == 2)
    #expect(reverted[0].old == .float(1) && reverted[1].old == .float(0))
}
