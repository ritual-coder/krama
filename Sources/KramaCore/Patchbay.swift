import Foundation

/// The five workspace lenses (KRAMA_SPEC.md section 12.2).
public enum KramaLens: String, Codable, CaseIterable, Sendable {
    case workbench
    case patchbay
    case board
    case stage3d
    case showDeck = "show_deck"
    case vault

    public var title: String {
        switch self {
        case .workbench: "Workbench"
        case .patchbay: "Patchbay"
        case .board: "Board"
        case .stage3d: "3D Stage"
        case .showDeck: "Show Deck"
        case .vault: "Vault"
        }
    }
}

/// 2D coordinates used for persistent node placement per lens.
public struct Point2D: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Cursor-anchored scroll-wheel zoom shared by Patchbay and Moodboard canvases.
public enum CanvasZoomMath {
    public static func cursorAnchoredScrollZoom(
        currentZoom: Double,
        currentPan: Point2D,
        cursorInCanvas: Point2D,
        scrollingDeltaY: Double,
        hasPreciseDeltas: Bool,
        minZoom: Double,
        maxZoom: Double
    ) -> (zoom: Double, pan: Point2D)? {
        let scaledDelta = hasPreciseDeltas ? scrollingDeltaY : (scrollingDeltaY * 14.0)
        guard abs(scaledDelta) > 0.001 else { return nil }
        let factor = exp(scaledDelta * 0.005)
        let nextZoom = min(max(currentZoom * factor, minZoom), maxZoom)
        guard abs(nextZoom - currentZoom) > 1e-6 else { return nil }
        let ratio = nextZoom / max(currentZoom, 1e-6)
        let nextPan = Point2D(
            x: cursorInCanvas.x - (cursorInCanvas.x - currentPan.x) * ratio,
            y: cursorInCanvas.y - (cursorInCanvas.y - currentPan.y) * ratio
        )
        return (nextZoom, nextPan)
    }
}

/// A reusable sub-graph or inline per-pane effect stack (`GroupNode`, Phase 7.1).
public struct GraphGroup: Identifiable, Codable, Hashable, Sendable {
    public let id: NodeID
    public var name: String
    public var memberIDs: [NodeID]
    public var promotedInputs: [String]
    public var promotedParams: [String]
    public var inlineStack: Bool

    public init(id: NodeID = NodeID(), name: String, memberIDs: [NodeID],
                promotedInputs: [String] = ["in"], promotedParams: [String] = [],
                inlineStack: Bool = false) {
        self.id = id
        self.name = name
        self.memberIDs = memberIDs
        self.promotedInputs = promotedInputs
        self.promotedParams = promotedParams
        self.inlineStack = inlineStack
    }
}

/// One recorded `krm` command emitted by an interactive Patchbay or canvas edit.
public struct CommandLogEntry: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let command: String
    public let source: String

    public init(timestamp: Date = Date(), command: String, source: String = "patchbay") {
        self.timestamp = timestamp
        self.command = command
        self.source = source
    }
}

/// Persistent Patchbay state: per-lens positions, pan/zoom, bypass/freeze/pin flags,
/// reusable groups, and the live command log.
public struct PatchbayState: Sendable {
    public var activeLens: KramaLens = .workbench
    public var positions: [KramaLens: [NodeID: Point2D]] = [:]
    public var panOffset: [KramaLens: Point2D] = [:]
    public var zoom: [KramaLens: Double] = [:]
    public var bypassed: Set<NodeID> = []
    public var frozen: Set<NodeID> = []
    public var pinnedToGlass: Set<NodeID> = []
    /// Per-node Inspector parameters exposed as live signal input sockets on the Patchbay card.
    public var exposedParams: [NodeID: [String]] = [:]
    public var groups: [GraphGroup] = []
    public var activeGroupID: NodeID?
    public private(set) var commandLog: [CommandLogEntry] = []
    public var maxCommandLog = 200

    public init() {}

    public mutating func setPosition(_ point: Point2D, for id: NodeID, lens: KramaLens = .patchbay) {
        positions[lens, default: [:]][id] = point
    }

    public func position(for id: NodeID, lens: KramaLens = .patchbay, fallbackIndex: Int = 0) -> Point2D {
        if let saved = positions[lens]?[id] { return saved }
        return Self.defaultGridPosition(index: fallbackIndex)
    }

    public static func defaultGridPosition(index: Int) -> Point2D {
        let cols = 4
        let col = index % cols
        let row = index / cols
        return Point2D(x: 40 + Double(col) * 260, y: 40 + Double(row) * 200)
    }

    public mutating func logCommand(_ command: String, source: String = "patchbay") {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        commandLog.append(CommandLogEntry(command: trimmed, source: source))
        if commandLog.count > maxCommandLog {
            commandLog.removeFirst(commandLog.count - maxCommandLog)
        }
    }

    public func isParamExposed(_ param: String, on id: NodeID) -> Bool {
        exposedParams[id]?.contains(param) ?? false
    }

    @discardableResult
    public mutating func toggleExposedParam(_ param: String, on id: NodeID) -> Bool {
        var list = exposedParams[id] ?? []
        if let idx = list.firstIndex(of: param) {
            list.remove(at: idx)
            exposedParams[id] = list.isEmpty ? nil : list
            return false
        } else {
            list.append(param)
            exposedParams[id] = list
            return true
        }
    }

    public mutating func setExposedParam(_ param: String, exposed: Bool, on id: NodeID) {
        var list = exposedParams[id] ?? []
        if exposed {
            if !list.contains(param) { list.append(param) }
            exposedParams[id] = list
        } else {
            list.removeAll { $0 == param }
            exposedParams[id] = list.isEmpty ? nil : list
        }
    }

    public mutating func removeNodeState(_ id: NodeID) {
        for lens in KramaLens.allCases {
            positions[lens]?[id] = nil
        }
        bypassed.remove(id)
        frozen.remove(id)
        pinnedToGlass.remove(id)
        exposedParams[id] = nil
        for idx in groups.indices {
            groups[idx].memberIDs.removeAll { $0 == id }
        }
        groups.removeAll { $0.id == id }
        if activeGroupID == id { activeGroupID = nil }
    }
}
