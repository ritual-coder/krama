import CoreGraphics

/// How panes tile an area: a binary tree of splits. Each split remembers how much of its
/// area the first side takes (`ratio`), so dragged sizes survive; `evenSplits` ignores the
/// ratios and draws every split at half.
public indirect enum PaneLayout: Sendable, Equatable {
    case pane(NodeID)
    /// `sideBySide` true puts `first` left of `second`; false puts it above.
    case split(sideBySide: Bool, ratio: Double, first: PaneLayout, second: PaneLayout)

    /// Panes in reading order (left to right, top to bottom within each split).
    public var panes: [NodeID] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, _, let a, let b): return a.panes + b.panes
        }
    }

    private static func divide(_ area: CGRect, sideBySide: Bool, ratio: Double, even: Bool) -> (CGRect, CGRect) {
        let r = CGFloat(even ? 0.5 : ratio)
        return sideBySide
            ? area.divided(atDistance: (area.width * r).rounded(), from: .minXEdge)
            : area.divided(atDistance: (area.height * r).rounded(), from: .minYEdge)
    }

    /// The rectangle of each pane inside `area` (origin top-left).
    public func frames(in area: CGRect, evenSplits: Bool = false) -> [NodeID: CGRect] {
        switch self {
        case .pane(let id):
            return [id: area]
        case .split(let sideBySide, let ratio, let a, let b):
            let (first, second) = Self.divide(area, sideBySide: sideBySide, ratio: ratio, even: evenSplits)
            return a.frames(in: first, evenSplits: evenSplits).merging(b.frames(in: second, evenSplits: evenSplits)) { x, _ in x }
        }
    }

    /// A boundary between the two sides of a split, which can be dragged.
    public struct Divider: Sendable, Equatable {
        /// The way to the split from the top of the tree: false = first side, true = second.
        public var path: [Bool]
        public var sideBySide: Bool
        /// The whole area the split divides, for turning a drag position into a ratio.
        public var area: CGRect
        /// Where the boundary is: an x for side-by-side splits, a y for stacked ones.
        public var position: CGFloat
    }

    public func dividers(in area: CGRect, evenSplits: Bool = false, path: [Bool] = []) -> [Divider] {
        guard case .split(let sideBySide, let ratio, let a, let b) = self else { return [] }
        let (first, second) = Self.divide(area, sideBySide: sideBySide, ratio: ratio, even: evenSplits)
        let here = Divider(path: path, sideBySide: sideBySide, area: area, position: sideBySide ? first.maxX : first.maxY)
        return [here] + a.dividers(in: first, evenSplits: evenSplits, path: path + [false])
            + b.dividers(in: second, evenSplits: evenSplits, path: path + [true])
    }

    /// The same layout with one split's ratio changed (kept between 0.1 and 0.9).
    public func settingRatio(_ ratio: Double, at path: [Bool]) -> PaneLayout {
        guard case .split(let sideBySide, let old, let a, let b) = self else { return self }
        guard let step = path.first else {
            return .split(sideBySide: sideBySide, ratio: min(max(ratio, 0.1), 0.9), first: a, second: b)
        }
        let rest = Array(path.dropFirst())
        return step ? .split(sideBySide: sideBySide, ratio: old, first: a, second: b.settingRatio(ratio, at: rest))
                    : .split(sideBySide: sideBySide, ratio: old, first: a.settingRatio(ratio, at: rest), second: b)
    }

    /// Split `target` in two, with `new` as the second half. Unchanged if `target` is absent.
    public func splitting(_ target: NodeID, with new: NodeID, sideBySide: Bool) -> PaneLayout {
        switch self {
        case .pane(let id):
            return id == target ? .split(sideBySide: sideBySide, ratio: 0.5, first: self, second: .pane(new)) : self
        case .split(let s, let r, let a, let b):
            return .split(sideBySide: s, ratio: r, first: a.splitting(target, with: new, sideBySide: sideBySide),
                          second: b.splitting(target, with: new, sideBySide: sideBySide))
        }
    }

    /// Where a dragged pane lands on another (KRAMA_SPEC.md Phase 3b step 7).
    public enum Side: String, Sendable, CaseIterable { case left, right, top, bottom, swap }

    /// Put `new` (not yet in the layout) beside `target` on `side`, splitting it in half.
    /// Unchanged if `target` is absent or `side` is `.swap`.
    public func inserting(_ new: NodeID, beside target: NodeID, on side: Side) -> PaneLayout {
        switch self {
        case .pane(let id):
            guard id == target else { return self }
            switch side {
            case .left: return .split(sideBySide: true, ratio: 0.5, first: .pane(new), second: self)
            case .right: return .split(sideBySide: true, ratio: 0.5, first: self, second: .pane(new))
            case .top: return .split(sideBySide: false, ratio: 0.5, first: .pane(new), second: self)
            case .bottom: return .split(sideBySide: false, ratio: 0.5, first: self, second: .pane(new))
            case .swap: return self
            }
        case .split(let s, let r, let a, let b):
            return .split(sideBySide: s, ratio: r, first: a.inserting(new, beside: target, on: side),
                          second: b.inserting(new, beside: target, on: side))
        }
    }

    /// Two panes trade places; every split keeps its shape.
    public func swapping(_ a: NodeID, _ b: NodeID) -> PaneLayout {
        switch self {
        case .pane(let id): return id == a ? .pane(b) : id == b ? .pane(a) : self
        case .split(let s, let r, let x, let y): return .split(sideBySide: s, ratio: r, first: x.swapping(a, b), second: y.swapping(a, b))
        }
    }

    /// Move pane `id` onto `target`: beside it on a side, or trading places. Unchanged when
    /// either is absent, they are the same pane, or `id` is the only pane.
    public func moving(_ id: NodeID, onto target: NodeID, side: Side) -> PaneLayout {
        guard id != target, panes.contains(id), panes.contains(target) else { return self }
        if side == .swap { return swapping(id, target) }
        guard let rest = removing(id) else { return self }
        return rest.inserting(id, beside: target, on: side)
    }

    /// Remove a pane; its sibling takes the freed space. nil when it was the last pane.
    public func removing(_ target: NodeID) -> PaneLayout? {
        switch self {
        case .pane(let id):
            return id == target ? nil : self
        case .split(let s, let r, let a, let b):
            switch (a.removing(target), b.removing(target)) {
            case (let x?, let y?): return .split(sideBySide: s, ratio: r, first: x, second: y)
            case (let x?, nil): return x
            case (nil, let y?): return y
            case (nil, nil): return nil
            }
        }
    }

    /// Depth of each leaf pane in the binary tree (root = 0).
    public func leafDepths(depth: Int = 0) -> [NodeID: Int] {
        switch self {
        case .pane(let id):
            return [id: depth]
        case .split(_, _, let a, let b):
            return a.leafDepths(depth: depth + 1).merging(b.leafDepths(depth: depth + 1)) { x, _ in x }
        }
    }

    /// Builds a balanced Binary Space Partitioning (BSP) tree from `panes`, recursively splitting
    /// each region along its longest axis (`width >= height`) at `ratio = 0.5`.
    public static func balancedBinaryTree(panes: [NodeID], in area: CGRect) -> PaneLayout? {
        guard !panes.isEmpty else { return nil }
        if panes.count == 1 { return .pane(panes[0]) }
        let safeW = area.width > 1 ? area.width : 1600
        let safeH = area.height > 1 ? area.height : 900
        let sideBySide = safeW >= safeH
        let mid = panes.count / 2
        let leftRect: CGRect
        let rightRect: CGRect
        if sideBySide {
            (leftRect, rightRect) = CGRect(x: area.minX, y: area.minY, width: safeW, height: safeH)
                .divided(atDistance: (safeW * 0.5).rounded(), from: .minXEdge)
        } else {
            (leftRect, rightRect) = CGRect(x: area.minX, y: area.minY, width: safeW, height: safeH)
                .divided(atDistance: (safeH * 0.5).rounded(), from: .minYEdge)
        }
        guard let first = balancedBinaryTree(panes: Array(panes[..<mid]), in: leftRect),
              let second = balancedBinaryTree(panes: Array(panes[mid...]), in: rightRect) else {
            return .pane(panes[0])
        }
        return .split(sideBySide: sideBySide, ratio: 0.5, first: first, second: second)
    }

    /// Inserts `new` into the binary tree by splitting the largest-area candidate leaf (breaking ties
    /// by shallowest tree depth) along its longest dimension (`width >= height`), keeping the tree
    /// balanced without disturbing unrelated panes or dragged divider ratios.
    public func insertingBalanced(
        _ new: NodeID,
        in area: CGRect,
        among candidates: Set<NodeID>? = nil,
        evenSplits: Bool = false
    ) -> PaneLayout {
        let safeArea = (area.width > 1 && area.height > 1) ? area : CGRect(x: 0, y: 0, width: 1600, height: 900)
        let leafFrames = frames(in: safeArea, evenSplits: evenSplits)
        let depths = leafDepths()
        let pool: [NodeID]
        if let candidates, !candidates.isEmpty {
            let filtered = panes.filter { candidates.contains($0) && leafFrames[$0] != nil }
            pool = filtered.isEmpty ? panes : filtered
        } else {
            pool = panes
        }
        guard let best = pool.max(by: { a, b in
            let fa = leafFrames[a] ?? .zero
            let fb = leafFrames[b] ?? .zero
            let areaA = fa.width * fa.height
            let areaB = fb.width * fb.height
            if abs(areaA - areaB) > 1.0 { return areaA < areaB }
            // Prefer shallower depth in the binary tree when areas are tied
            return (depths[a] ?? 0) > (depths[b] ?? 0)
        }) else {
            return self
        }
        let targetFrame = leafFrames[best] ?? safeArea
        let sideBySide = targetFrame.width >= targetFrame.height
        return splitting(best, with: new, sideBySide: sideBySide)
    }
}
