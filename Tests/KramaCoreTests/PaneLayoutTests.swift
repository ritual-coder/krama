import CoreGraphics
import Testing
@testable import KramaCore

@Test func splitsHalveTheTargetPane() {
    let a = NodeID(), b = NodeID(), c = NodeID()
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    var layout = PaneLayout.pane(a)
    #expect(layout.frames(in: area) == [a: area])

    layout = layout.splitting(a, with: b, sideBySide: true)       // a | b
    layout = layout.splitting(b, with: c, sideBySide: false)      // a | b over c
    #expect(layout.panes == [a, b, c])
    #expect(layout.frames(in: area) == [
        a: CGRect(x: 0, y: 0, width: 400, height: 600),
        b: CGRect(x: 400, y: 0, width: 400, height: 300),
        c: CGRect(x: 400, y: 300, width: 400, height: 300),
    ])
    #expect(layout.splitting(NodeID(), with: NodeID(), sideBySide: true) == layout)  // unknown target
}

@Test func closingAPaneGivesItsSiblingTheSpace() {
    let a = NodeID(), b = NodeID(), c = NodeID()
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    let layout = PaneLayout.pane(a).splitting(a, with: b, sideBySide: true).splitting(b, with: c, sideBySide: false)

    let withoutB = layout.removing(b)
    #expect(withoutB?.frames(in: area) == [
        a: CGRect(x: 0, y: 0, width: 400, height: 600),
        c: CGRect(x: 400, y: 0, width: 400, height: 600),
    ])
    #expect(withoutB?.removing(a) == .pane(c))
    #expect(PaneLayout.pane(a).removing(a) == nil)
}

@Test func dividersDragAndEvenSplitsIgnoreThem() {
    let a = NodeID(), b = NodeID(), c = NodeID()
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    let layout = PaneLayout.pane(a).splitting(a, with: b, sideBySide: true).splitting(b, with: c, sideBySide: false)

    let dividers = layout.dividers(in: area)
    #expect(dividers.count == 2)
    #expect(dividers[0].path == [] && dividers[0].sideBySide && dividers[0].position == 400)       // a | b
    #expect(dividers[1].path == [true] && !dividers[1].sideBySide && dividers[1].position == 300)  // b over c

    let dragged = layout.settingRatio(0.25, at: []).settingRatio(0.8, at: [true])
    #expect(dragged.frames(in: area) == [
        a: CGRect(x: 0, y: 0, width: 200, height: 600),
        b: CGRect(x: 200, y: 0, width: 600, height: 480),
        c: CGRect(x: 200, y: 480, width: 600, height: 120),
    ])
    #expect(dragged.frames(in: area, evenSplits: true) == layout.frames(in: area))  // fixed-half mode
    #expect(layout.settingRatio(0.01, at: []).dividers(in: area)[0].position == 80)  // kept to at least 10%
    #expect(dragged.removing(c)?.frames(in: area)[a] == CGRect(x: 0, y: 0, width: 200, height: 600))  // a ratio survives a close
}

@Test func panesMoveBesideAnotherOrSwap() {
    let a = NodeID(), b = NodeID(), c = NodeID()
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    let start = PaneLayout.pane(a).splitting(a, with: b, sideBySide: true).splitting(b, with: c, sideBySide: false)  // a | b over c

    let left = start.moving(c, onto: a, side: .left)  // c | a, then b on the right
    #expect(left.panes == [c, a, b])
    #expect(left.frames(in: area)[c] == CGRect(x: 0, y: 0, width: 200, height: 600))
    #expect(left.frames(in: area)[b] == CGRect(x: 400, y: 0, width: 400, height: 600))  // b takes c's freed space

    let top = start.moving(a, onto: c, side: .top)  // b over (a over c), alone in the window
    #expect(top.panes == [b, a, c])

    let swapped = start.moving(a, onto: c, side: .swap)  // shapes kept, places traded
    #expect(swapped.panes == [c, b, a])
    #expect(swapped.frames(in: area)[c] == start.frames(in: area)[a])

    #expect(start.moving(a, onto: a, side: .right) == start)   // onto itself: nothing
    #expect(PaneLayout.pane(a).moving(a, onto: b, side: .left) == .pane(a))  // absent target
}

@Test func balancedBinaryTreeAndIncrementalInsertionAvoidSlivers() throws {
    let area = CGRect(x: 0, y: 0, width: 1600, height: 900)
    let ids = (0..<8).map { _ in NodeID() }

    // 1. 4 panes -> exact 2x2 balanced binary tree (depth 2, all 800x450)
    let tree4 = try #require(PaneLayout.balancedBinaryTree(panes: Array(ids[0..<4]), in: area))
    let frames4 = tree4.frames(in: area)
    #expect(tree4.leafDepths().values.allSatisfy { $0 == 2 })
    for id in ids[0..<4] {
        let f = try #require(frames4[id])
        #expect(f.width == 800 && f.height == 450)
    }

    // 2. 8 panes -> balanced binary tree (depth 3, all 400x450)
    let tree8 = try #require(PaneLayout.balancedBinaryTree(panes: ids, in: area))
    let frames8 = tree8.frames(in: area)
    #expect(tree8.leafDepths().values.allSatisfy { $0 == 3 })
    for id in ids {
        let f = try #require(frames8[id])
        #expect(f.width == 400 && f.height == 450)
    }

    // 3. Incremental insertion of 4 previews beside a terminal keeps terminal at 50% and tiles previews 2x2
    let term = NodeID()
    let p1 = NodeID(), p2 = NodeID(), p3 = NodeID(), p4 = NodeID()
    var layout = PaneLayout.pane(term).splitting(term, with: p1, sideBySide: true)
    layout = layout.insertingBalanced(p2, in: area, among: [p1])
    layout = layout.insertingBalanced(p3, in: area, among: [p1, p2])
    layout = layout.insertingBalanced(p4, in: area, among: [p1, p2, p3])

    let frames = layout.frames(in: area)
    #expect(frames[term] == CGRect(x: 0, y: 0, width: 800, height: 900))
    for p in [p1, p2, p3, p4] {
        let f = try #require(frames[p])
        #expect(f.width == 400 && f.height == 450)
    }
}
