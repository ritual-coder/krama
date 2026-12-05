import Foundation

/// State and descriptor generator for Krama's Control Surface and per-pane Max/MSP-style
/// Presentation Mode (`KRAMA_SPEC.md` Phase 6.4).
public struct ControlSurfaceState: Sendable, Equatable {
    /// How the Control Surface chooses which descriptors to generate controls for.
    public enum Scope: String, Sendable, CaseIterable, Equatable {
        case auto
        case pinned
        case focused

        public var label: String {
            switch self {
            case .auto: "All Panes"
            case .pinned: "Pinned"
            case .focused: "Focused"
            }
        }
    }

    /// One parameter descriptor pinned to the Control Surface / a pane's presentation view.
    public struct PinnedControl: Sendable, Equatable, Identifiable {
        public var nodeName: String
        public var paramName: String
        public var alias: String?
        public var bank: String?

        public var id: String { "\(nodeName)/\(paramName)" }

        public init(nodeName: String, paramName: String, alias: String? = nil, bank: String? = nil) {
            self.nodeName = nodeName
            self.paramName = paramName
            self.alias = alias
            self.bank = bank
        }
    }

    /// Lightweight descriptor snapshot of a graph node used to generate Control Surface widgets.
    public struct NodeSnapshot: Sendable, Equatable {
        public var name: String
        public var kind: String
        public var specs: [ParamSpec]
        public var values: [String: ParamValue]
        public var isFocused: Bool

        public init(
            name: String,
            kind: String,
            specs: [ParamSpec],
            values: [String: ParamValue],
            isFocused: Bool = false
        ) {
            self.name = name
            self.kind = kind
            self.specs = specs
            self.values = values
            self.isFocused = isFocused
        }
    }

    /// One generated control widget derived from a `ParamSpec` descriptor.
    public struct SurfaceControl: Sendable, Equatable, Identifiable {
        public var id: String { "\(nodeName)/\(spec.name)" }
        public var nodeName: String
        public var nodeKind: String
        public var spec: ParamSpec
        public var value: ParamValue?
        public var displayLabel: String
        public var bank: String
        public var isPinned: Bool

        public init(
            nodeName: String,
            nodeKind: String,
            spec: ParamSpec,
            value: ParamValue?,
            displayLabel: String,
            bank: String,
            isPinned: Bool
        ) {
            self.nodeName = nodeName
            self.nodeKind = nodeKind
            self.spec = spec
            self.value = value
            self.displayLabel = displayLabel
            self.bank = bank
            self.isPinned = isPinned
        }
    }

    public var pinned: [PinnedControl] = []
    public var presentationPanes: Set<String> = []
    public var scope: Scope = .auto

    public init(pinned: [PinnedControl] = [], presentationPanes: Set<String> = [], scope: Scope = .auto) {
        self.pinned = pinned
        self.presentationPanes = presentationPanes
        self.scope = scope
    }

    /// True if `(node, param)` is currently pinned to the Control Surface.
    public func isPinned(node: String, param: String) -> Bool {
        pinned.contains { $0.nodeName == node && $0.paramName == param }
    }

    /// Return the metadata entry for a pinned control, if present.
    public func pinEntry(node: String, param: String) -> PinnedControl? {
        pinned.first { $0.nodeName == node && $0.paramName == param }
    }

    /// All pinned controls belonging to `node`, in pin order.
    public func pinnedControls(for node: String) -> [PinnedControl] {
        pinned.filter { $0.nodeName == node }
    }

    /// Pin a parameter descriptor (or update its alias/bank if already pinned).
    public mutating func pin(node: String, param: String, alias: String? = nil, bank: String? = nil) {
        if let idx = pinned.firstIndex(where: { $0.nodeName == node && $0.paramName == param }) {
            if let alias { pinned[idx].alias = alias }
            if let bank { pinned[idx].bank = bank }
            return
        }
        pinned.append(PinnedControl(nodeName: node, paramName: param, alias: alias, bank: bank))
    }

    /// Unpin a parameter descriptor.
    public mutating func unpin(node: String, param: String) {
        pinned.removeAll { $0.nodeName == node && $0.paramName == param }
    }

    /// Toggle whether `(node, param)` is pinned; returns the resulting pinned state.
    @discardableResult
    public mutating func togglePin(node: String, param: String) -> Bool {
        if isPinned(node: node, param: param) {
            unpin(node: node, param: param)
            return false
        }
        pin(node: node, param: param)
        return true
    }

    /// Reorder a pinned control within `pinned`.
    public mutating func movePin(node: String, param: String, toIndex: Int) {
        guard let fromIdx = pinned.firstIndex(where: { $0.nodeName == node && $0.paramName == param }) else { return }
        let entry = pinned.remove(at: fromIdx)
        let clamped = min(max(0, toIndex), pinned.count)
        pinned.insert(entry, at: clamped)
    }

    /// True when `node` is in Max/MSP-style Presentation Mode (showing only pinned controls).
    public func isPresentationMode(node: String) -> Bool {
        presentationPanes.contains(node)
    }

    /// Enable or disable Presentation Mode for `node`.
    public mutating func setPresentationMode(node: String, enabled: Bool) {
        if enabled {
            presentationPanes.insert(node)
        } else {
            presentationPanes.remove(node)
        }
    }

    /// Toggle Presentation Mode for `node`; returns the new state.
    @discardableResult
    public mutating func togglePresentationMode(node: String) -> Bool {
        let next = !isPresentationMode(node: node)
        setPresentationMode(node: node, enabled: next)
        return next
    }

    /// Parameter specs visible in a pane's inspector: only pinned specs when Presentation Mode is ON.
    public func visibleSpecs(forNode nodeName: String, specs: [ParamSpec]) -> [ParamSpec] {
        guard isPresentationMode(node: nodeName) else { return specs }
        let byName = Dictionary(uniqueKeysWithValues: specs.map { ($0.name, $0) })
        return pinnedControls(for: nodeName).compactMap { byName[$0.paramName] }
    }

    /// Keep pins and presentation flags synced when a node is renamed.
    public mutating func renameNode(from oldName: String, to newName: String) {
        guard oldName != newName else { return }
        for i in pinned.indices where pinned[i].nodeName == oldName {
            pinned[i].nodeName = newName
        }
        if presentationPanes.remove(oldName) != nil {
            presentationPanes.insert(newName)
        }
    }

    /// Clean up pins and presentation flags when a node is closed/removed.
    public mutating func removeNode(_ name: String) {
        pinned.removeAll { $0.nodeName == name }
        presentationPanes.remove(name)
    }

    /// Generate the live Control Surface descriptors from the current node snapshots.
    public func controls(from nodes: [NodeSnapshot], scope: Scope? = nil) -> [SurfaceControl] {
        let activeScope = scope ?? self.scope
        let nodeByName = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })

        func makeControl(node: NodeSnapshot, spec: ParamSpec, pin: PinnedControl?) -> SurfaceControl {
            let label = pin?.alias?.isEmpty == false ? pin!.alias! : spec.label
            let bank = pin?.bank?.isEmpty == false ? pin!.bank! : node.name
            return SurfaceControl(
                nodeName: node.name,
                nodeKind: node.kind,
                spec: spec,
                value: node.values[spec.name],
                displayLabel: label,
                bank: bank,
                isPinned: pin != nil
            )
        }

        switch activeScope {
        case .pinned:
            return pinned.compactMap { entry in
                guard let node = nodeByName[entry.nodeName],
                      let spec = node.specs.first(where: { $0.name == entry.paramName }) else { return nil }
                return makeControl(node: node, spec: spec, pin: entry)
            }

        case .focused:
            guard let focused = nodes.first(where: \.isFocused) ?? nodes.first else { return [] }
            let specs = visibleSpecs(forNode: focused.name, specs: focused.specs)
            return specs.map { spec in
                makeControl(node: focused, spec: spec, pin: pinEntry(node: focused.name, param: spec.name))
            }

        case .auto:
            var out: [SurfaceControl] = []
            var seen: Set<String> = []

            // Pinned controls come first so user/agent-curated controls sit right at the top.
            for entry in pinned {
                guard let node = nodeByName[entry.nodeName],
                      let spec = node.specs.first(where: { $0.name == entry.paramName }) else { continue }
                let key = "\(node.name)/\(spec.name)"
                if seen.insert(key).inserted {
                    out.append(makeControl(node: node, spec: spec, pin: entry))
                }
            }

            // Auto-generate performance descriptors from each active node (skipping nodes whose
            // presentation mode restricts them strictly to their pinned subset).
            for node in nodes {
                if isPresentationMode(node: node.name) { continue }
                let candidateSpecs = Self.autoDescriptorSpecs(for: node)
                for spec in candidateSpecs {
                    let key = "\(node.name)/\(spec.name)"
                    if seen.insert(key).inserted {
                        out.append(makeControl(node: node, spec: spec, pin: pinEntry(node: node.name, param: spec.name)))
                    }
                }
            }
            return out
        }
    }

    /// Selects the most performance-relevant parameter descriptors for auto-generated surfaces
    /// (local shader/ISF inputs plus primary stage/playback/mix/cue controls, skipping boilerplate fit/size).
    private static func autoDescriptorSpecs(for node: NodeSnapshot) -> [ParamSpec] {
        let local = node.specs.filter(\.local)
        if !local.isEmpty {
            return local
        }
        let ignoredGroups: Set<String> = ["Image", "Sharing"]
        let primary = node.specs.filter { !ignoredGroups.contains($0.group) }
        return primary.isEmpty ? node.specs : primary
    }
}
