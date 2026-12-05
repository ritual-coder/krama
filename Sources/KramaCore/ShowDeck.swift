import Foundation

/// Layer compositing blend modes used by `MixNode`, `BlendNode`, and `ShowDeck` (KRAMA_SPEC.md Phase 6.2).
public enum BlendMode: String, CaseIterable, Sendable, Codable, Equatable {
    case normal
    case multiply
    case darken
    case colorBurn = "color_burn"
    case add
    case screen
    case lighten
    case colorDodge = "color_dodge"
    case overlay
    case softLight = "soft_light"
    case hardLight = "hard_light"
    case difference
    case exclusion
    case subtract

    public var id: Int32 {
        switch self {
        case .normal: 0
        case .add: 1
        case .screen: 2
        case .multiply: 3
        case .overlay: 4
        case .difference: 5
        case .darken: 6
        case .lighten: 7
        case .subtract: 8
        case .exclusion: 9
        case .colorBurn: 10
        case .colorDodge: 11
        case .softLight: 12
        case .hardLight: 13
        }
    }

    public var label: String {
        switch self {
        case .normal: "Normal"
        case .multiply: "Multiply"
        case .darken: "Darken"
        case .colorBurn: "Color Burn"
        case .add: "Add"
        case .screen: "Screen"
        case .lighten: "Lighten"
        case .colorDodge: "Color Dodge"
        case .overlay: "Overlay"
        case .softLight: "Soft Light"
        case .hardLight: "Hard Light"
        case .difference: "Difference"
        case .exclusion: "Exclusion"
        case .subtract: "Subtract"
        }
    }

    public static var choiceLabels: [String] { allCases.map(\.label) }

    public static func from(label: String) -> BlendMode? {
        let norm = Self.normalize(label)
        return allCases.first { Self.normalize($0.rawValue) == norm || Self.normalize($0.label) == norm }
    }

    private static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
    }
}

/// Clock boundary a clip or column waits for before starting (Resolume-style quantization).
public enum LaunchQuantization: String, CaseIterable, Sendable, Codable, Equatable {
    case free
    case beat1
    case beat2
    case bar1
    case bar2
    case bar4

    public var beats: Double {
        switch self {
        case .free: 0
        case .beat1: 1
        case .beat2: 2
        case .bar1: 4
        case .bar2: 8
        case .bar4: 16
        }
    }

    public var label: String {
        switch self {
        case .free: "Free"
        case .beat1: "1 Beat"
        case .beat2: "2 Beats"
        case .bar1: "1 Bar"
        case .bar2: "2 Bars"
        case .bar4: "4 Bars"
        }
    }

    public static func from(name: String) -> LaunchQuantization? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "free", "none", "0", "off": return .free
        case "1b", "1beat", "1 beat", "beat1", "beat": return .beat1
        case "2b", "2beats", "2 beats", "beat2": return .beat2
        case "1bar", "1 bar", "bar1", "bar", "4b": return .bar1
        case "2bars", "2 bars", "2bar", "bar2", "8b": return .bar2
        case "4bars", "4 bars", "4bar", "bar4", "16b": return .bar4
        default: return allCases.first { $0.rawValue.lowercased() == clean }
        }
    }

    /// The beat timestamp when a trigger requested at `currentBeat` should fire, or `nil` for immediate launch.
    public func nextTriggerBeat(after currentBeat: Double) -> Double? {
        guard beats > 0 else { return nil }
        let safe = max(0, currentBeat)
        return (floor(safe / beats) + 1.0) * beats
    }
}

/// What a layer does automatically when the current clip finishes playing (`ClipAutopilot`).
public enum ClipAutopilot: String, CaseIterable, Sendable, Codable, Equatable {
    case off
    case next
    case previous
    case random
    case first

    public var label: String {
        switch self {
        case .off: "Off"
        case .next: "Next"
        case .previous: "Prev"
        case .random: "Random"
        case .first: "First"
        }
    }

    public static func from(name: String) -> ClipAutopilot? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "prev": return .previous
        default: return allCases.first { $0.rawValue == clean }
        }
    }

    /// Chooses the next populated column in the layer after `current` finishes, or `nil` for `off`.
    public func nextColumn(after current: Int, populatedColumns: [Int], stepCount: Int = 0) -> Int? {
        guard !populatedColumns.isEmpty else { return nil }
        let sorted = Array(Set(populatedColumns)).sorted()
        switch self {
        case .off:
            return nil
        case .first:
            return sorted.first
        case .next:
            if let idx = sorted.firstIndex(of: current) {
                return sorted[(idx + 1) % sorted.count]
            }
            return sorted.first { $0 > current } ?? sorted.first
        case .previous:
            if let idx = sorted.firstIndex(of: current) {
                return sorted[(idx - 1 + sorted.count) % sorted.count]
            }
            return sorted.last { $0 < current } ?? sorted.last
        case .random:
            if sorted.count == 1 { return sorted[0] }
            let candidates = sorted.filter { $0 != current }
            var hash = UInt64(bitPattern: Int64(current &* 31 &+ stepCount &+ 1)) &* 0x9E37_79B9_7F4A_7C15
            hash ^= hash >> 29
            return candidates[Int(hash % UInt64(candidates.count))]
        }
    }
}

/// Pure, headless state and scheduling engine for Krama's Show Deck (KRAMA_SPEC.md Phase 6.2):
/// layer stack, clip grid, quantized launches, autopilot, beat-matched loop scaling, and Preview/Program blind staging.
public struct ShowDeckState: Sendable, Equatable {
    public struct QueuedLaunch: Sendable, Equatable {
        public var column: Int
        public var targetBeat: Double
        public var isPreview: Bool
    }

    public struct Layer: Sendable, Equatable {
        public var name: String
        public var blendMode: BlendMode = .normal
        public var opacity: Double = 1.0
        public var bypass = false
        public var solo = false
        public var activeColumn: Int? = nil
        public var previewColumn: Int? = nil
        public var queued: QueuedLaunch? = nil

        public init(name: String, blendMode: BlendMode = .normal, opacity: Double = 1.0) {
            self.name = name
            self.blendMode = blendMode
            self.opacity = opacity
        }
    }

    public struct Clip: Sendable, Equatable {
        public var title: String
        public var sourcePath: String?
        public var nodeName: String?
        public var kind: String
        public var quantize: LaunchQuantization = .bar1
        public var autopilot: ClipAutopilot = .off
        public var beatSync = false
        public var targetBeats: Double = 8.0
        public var loop = true

        public init(
            title: String,
            sourcePath: String? = nil,
            nodeName: String? = nil,
            kind: String = "video",
            quantize: LaunchQuantization = .bar1,
            autopilot: ClipAutopilot = .off,
            beatSync: Bool = false,
            targetBeats: Double = 8.0,
            loop: Bool = true
        ) {
            self.title = title
            self.sourcePath = sourcePath
            self.nodeName = nodeName
            self.kind = kind
            self.quantize = quantize
            self.autopilot = autopilot
            self.beatSync = beatSync
            self.targetBeats = max(0.25, targetBeats)
            self.loop = loop
        }
    }

    public struct LaunchEvent: Sendable, Equatable {
        public var layer: Int
        public var column: Int
        public var isPreview: Bool
    }

    public var layers: [Layer]
    public var columns: Int
    /// Clips indexed by `layer * columns + column` via helper key `SlotKey`.
    public var clips: [String: Clip] = [:]
    /// Blind-edit mode: launches/edits target Preview without touching live Program until `takePreviewToProgram()`.
    public var blindPreview = false
    /// `0.0` = Program bus, `1.0` = Preview bus.
    public var crossfader = 0.0
    public var defaultQuantize: LaunchQuantization = .bar1
    private var autopilotStep = 0

    public init(layers: Int = 3, columns: Int = 4) {
        let count = max(1, layers)
        self.layers = (1...count).map { Layer(name: "Layer \($0)") }
        self.columns = max(1, columns)
    }

    private static func key(_ layer: Int, _ column: Int) -> String { "\(layer):\(column)" }

    public func clip(layer: Int, column: Int) -> Clip? {
        clips[Self.key(layer, column)]
    }

    public mutating func setClip(_ clip: Clip?, layer: Int, column: Int) {
        guard layers.indices.contains(layer), (0..<columns).contains(column) else { return }
        if let clip {
            clips[Self.key(layer, column)] = clip
        } else {
            clips.removeValue(forKey: Self.key(layer, column))
            if layers[layer].activeColumn == column { layers[layer].activeColumn = nil }
            if layers[layer].previewColumn == column { layers[layer].previewColumn = nil }
            if layers[layer].queued?.column == column { layers[layer].queued = nil }
        }
    }

    public mutating func addLayer(name: String? = nil) {
        let idx = layers.count + 1
        layers.append(Layer(name: name ?? "Layer \(idx)"))
    }

    public mutating func addColumn() {
        columns += 1
    }

    public func populatedColumns(in layer: Int) -> [Int] {
        guard layers.indices.contains(layer) else { return [] }
        return (0..<columns).filter { clip(layer: layer, column: $0) != nil }
    }

    /// Effective column shown by the Program or Preview bus for `layer`.
    public func effectiveColumn(layer: Int, preview: Bool) -> Int? {
        guard layers.indices.contains(layer) else { return nil }
        return preview ? (layers[layer].previewColumn ?? layers[layer].activeColumn) : layers[layer].activeColumn
    }

    /// Computes playback rate so a video loop of `durationSeconds` fits `targetBeats` cleanly at `bpm` (Phosphor FX style).
    public static func beatSyncedSpeed(durationSeconds: Double, bpm: Double, targetBeats: Double) -> Double {
        guard durationSeconds > 0.05, bpm > 0, targetBeats > 0 else { return 1.0 }
        let targetDuration = (60.0 / bpm) * targetBeats
        let raw = durationSeconds / max(targetDuration, 0.05)
        return min(max(raw, 0.1), 8.0)
    }

    /// Request launching `(layer, column)`. Fires immediately when quantization is `.free` (or in blind Preview),
    /// otherwise queues until the next clock boundary. Returns events launched immediately.
    @discardableResult
    public mutating func launch(layer: Int, column: Int, currentBeat: Double, forceImmediate: Bool = false, bypassPreview: Bool = false) -> [LaunchEvent] {
        guard layers.indices.contains(layer), (0..<columns).contains(column),
              let slot = clip(layer: layer, column: column)
        else { return [] }

        let targetPreview = bypassPreview ? false : blindPreview
        let quant = (forceImmediate || targetPreview) ? LaunchQuantization.free : slot.quantize
        if let beat = quant.nextTriggerBeat(after: currentBeat) {
            layers[layer].queued = QueuedLaunch(column: column, targetBeat: beat, isPreview: targetPreview)
            return []
        }
        layers[layer].queued = nil
        if targetPreview {
            layers[layer].previewColumn = column
        } else {
            layers[layer].activeColumn = column
            if !blindPreview { layers[layer].previewColumn = nil }
        }
        return [LaunchEvent(layer: layer, column: column, isPreview: targetPreview)]
    }

    /// Launch every populated cell in `column` simultaneously on the clock.
    @discardableResult
    public mutating func launchColumn(_ column: Int, currentBeat: Double, forceImmediate: Bool = false) -> [LaunchEvent] {
        guard (0..<columns).contains(column) else { return [] }
        var immediate: [LaunchEvent] = []
        for layer in layers.indices {
            if clip(layer: layer, column: column) != nil {
                immediate.append(contentsOf: launch(layer: layer, column: column, currentBeat: currentBeat, forceImmediate: forceImmediate))
            } else if !blindPreview {
                // In Resolume column launches, empty slots clear the layer unless blind-editing or preserved.
                if forceImmediate {
                    layers[layer].activeColumn = nil
                    layers[layer].queued = nil
                }
            }
        }
        return immediate
    }

    public mutating func clearLayer(_ layer: Int, previewOnly: Bool? = nil) {
        guard layers.indices.contains(layer) else { return }
        let targetPreview = previewOnly ?? blindPreview
        if targetPreview {
            layers[layer].previewColumn = nil
        } else {
            layers[layer].activeColumn = nil
            layers[layer].queued = nil
        }
    }

    private var lastClockBeat: Double = 0

    /// Advance the deck clock and fire any quantized launches whose `targetBeat` has arrived.
    public mutating func advanceClock(currentBeat: Double) -> [LaunchEvent] {
        let rewound = currentBeat + 0.5 < lastClockBeat
        lastClockBeat = currentBeat
        var fired: [LaunchEvent] = []
        for layer in layers.indices {
            guard let q = layers[layer].queued, (rewound || currentBeat >= q.targetBeat) else { continue }
            layers[layer].queued = nil
            if q.isPreview {
                layers[layer].previewColumn = q.column
            } else {
                layers[layer].activeColumn = q.column
            }
            fired.append(LaunchEvent(layer: layer, column: q.column, isPreview: q.isPreview))
        }
        return fired
    }

    /// Trigger autopilot transition when the active clip in `layer` finishes playback.
    @discardableResult
    public mutating func clipEnded(layer: Int, currentBeat: Double) -> [LaunchEvent] {
        guard layers.indices.contains(layer),
              let current = layers[layer].activeColumn,
              let slot = clip(layer: layer, column: current),
              slot.autopilot != .off,
              let next = slot.autopilot.nextColumn(after: current, populatedColumns: populatedColumns(in: layer), stepCount: autopilotStep)
        else { return [] }
        autopilotStep += 1
        return launch(layer: layer, column: next, currentBeat: currentBeat, forceImmediate: true, bypassPreview: true)
    }

    /// Commit all blind Preview edits/cues cleanly onto live Program and reset crossfader to Program (`0`).
    @discardableResult
    public mutating func takePreviewToProgram() -> [LaunchEvent] {
        var events: [LaunchEvent] = []
        for i in layers.indices {
            if let col = layers[i].previewColumn {
                layers[i].activeColumn = col
                layers[i].previewColumn = nil
                layers[i].queued = nil
                if clip(layer: i, column: col) != nil {
                    events.append(LaunchEvent(layer: i, column: col, isPreview: false))
                }
            }
        }
        crossfader = 0.0
        return events
    }
}
