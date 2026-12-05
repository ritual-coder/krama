import Foundation

/// The four kinds of stream a wire can carry (KRAMA_SPEC.md section 5.2).
public enum WireType: String, Sendable, Codable {
    case texture, signal, geometry, data
}

public struct Port: Hashable, Sendable, Codable {
    public var name: String
    public var type: WireType
    /// When `true`, multiple incoming wires may connect to this input socket simultaneously (e.g. `render3d:geometry`, `merge3d:geometry`).
    public var multiple: Bool
    /// When `true`, this socket is polymorphic and accepts/connects to any `WireType` (e.g. `monitor` probe node).
    public var anyType: Bool

    public init(_ name: String, _ type: WireType, multiple: Bool = false, anyType: Bool = false) {
        self.name = name
        self.type = type
        self.multiple = multiple
        self.anyType = anyType
    }

    private enum CodingKeys: String, CodingKey { case name, type, multiple, anyType }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decode(WireType.self, forKey: .type)
        multiple = try c.decodeIfPresent(Bool.self, forKey: .multiple) ?? false
        anyType = try c.decodeIfPresent(Bool.self, forKey: .anyType) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(type, forKey: .type)
        if multiple { try c.encode(true, forKey: .multiple) }
        if anyType { try c.encode(true, forKey: .anyType) }
    }
}

public struct NodeID: Hashable, Sendable, Codable {
    public let raw: UUID
    public init() { raw = UUID() }
}

public enum ParamValue: Hashable, Sendable, Codable {
    case float(Double), int(Int), bool(Bool), string(String)
}

/// The description of a node: what the graph, undo and (later) `.studio.toml` see.
/// The live GPU object for a node is a `CanvasNode` in KramaRender, looked up by `id`.
public struct NodeRecord: Hashable, Sendable, Codable {
    public let id: NodeID
    public var name: String
    public var kind: String
    public var inputs: [Port]
    public var outputs: [Port]
    public var params: [String: ParamValue]

    public init(name: String, kind: String, inputs: [Port] = [], outputs: [Port] = [],
                params: [String: ParamValue] = [:]) {
        id = NodeID()
        self.name = name; self.kind = kind; self.inputs = inputs; self.outputs = outputs; self.params = params
    }
}

public struct Wire: Hashable, Sendable, Codable {
    public var from: NodeID, fromPort: String
    public var to: NodeID, toPort: String
}

public enum GraphError: Error, Equatable {
    case duplicateName(String)
    case unknownNode
    case unknownPort(String)
    case typeMismatch(from: WireType, to: WireType)
    case wouldCreateCycle
    /// Empty, or starting with @ (kept for references like @sel).
    case invalidName(String)
}

/// An immutable picture of the graph. It is a value, so the render side can hold one
/// while the main thread edits the next.
public struct GraphSnapshot: Sendable, Equatable {
    public internal(set) var nodes: [NodeID: NodeRecord] = [:]
    public internal(set) var wires: Set<Wire> = []

    public func node(named name: String) -> NodeRecord? { nodes.values.first { $0.name == name } }

    func upstream(of id: NodeID) -> [NodeID] { wires.filter { $0.to == id }.map(\.from) }

    /// Pull-based evaluation: only nodes that feed a sink, each after everything it reads from.
    /// Nodes nobody looks at are not in the result, so they cost nothing.
    public func evaluationOrder(for sinks: [NodeID]) -> [NodeID] {
        var order: [NodeID] = [], seen: Set<NodeID> = []
        func visit(_ id: NodeID) {
            guard nodes[id] != nil, seen.insert(id).inserted else { return }
            // Sorted so the order is the same every frame for the same graph.
            for up in upstream(of: id).sorted(by: { $0.raw.uuidString < $1.raw.uuidString }) { visit(up) }
            order.append(id)
        }
        sinks.forEach(visit)
        return order
    }

    func reaches(_ start: NodeID, _ target: NodeID) -> Bool {
        var stack = [start], seen: Set<NodeID> = []
        while let id = stack.popLast() {
            if id == target { return true }
            if seen.insert(id).inserted { stack.append(contentsOf: wires.filter { $0.from == id }.map(\.to)) }
        }
        return false
    }
}

/// The editable graph. Every edit publishes a new snapshot.
public struct Graph: Sendable {
    public private(set) var snapshot = GraphSnapshot()

    public init() {}

    private mutating func commit(_ next: GraphSnapshot) {
        snapshot = next
    }

    @discardableResult
    public mutating func add(_ node: NodeRecord) throws -> NodeID {
        guard snapshot.node(named: node.name) == nil else { throw GraphError.duplicateName(node.name) }
        var next = snapshot
        next.nodes[node.id] = node
        commit(next)
        return node.id
    }

    public mutating func rename(_ id: NodeID, to name: String) throws {
        guard snapshot.nodes[id] != nil else { throw GraphError.unknownNode }
        guard !name.isEmpty, !name.hasPrefix("@") else { throw GraphError.invalidName(name) }
        guard snapshot.node(named: name) == nil else { throw GraphError.duplicateName(name) }
        var next = snapshot
        next.nodes[id]!.name = name
        commit(next)
    }

    public mutating func remove(_ id: NodeID) throws {
        guard snapshot.nodes[id] != nil else { throw GraphError.unknownNode }
        var next = snapshot
        next.nodes[id] = nil
        next.wires = next.wires.filter { $0.from != id && $0.to != id }
        commit(next)
    }

    /// Connect an output to an input. Single-wire inputs replace any existing wire;
    /// multi-wire inputs (`port.multiple == true`) accumulate all connected sources.
    public mutating func connect(_ from: NodeID, _ fromPort: String, to: NodeID, _ toPort: String) throws {
        guard let source = snapshot.nodes[from], let target = snapshot.nodes[to] else { throw GraphError.unknownNode }
        guard let out = source.outputs.first(where: { $0.name == fromPort }) else { throw GraphError.unknownPort(fromPort) }
        guard let input = target.inputs.first(where: { $0.name == toPort }) else { throw GraphError.unknownPort(toPort) }
        guard out.type == input.type || out.anyType || input.anyType else { throw GraphError.typeMismatch(from: out.type, to: input.type) }
        guard !snapshot.reaches(to, from) else { throw GraphError.wouldCreateCycle }
        var next = snapshot
        if !input.multiple {
            next.wires = next.wires.filter { !($0.to == to && $0.toPort == toPort) }
        }
        next.wires.insert(Wire(from: from, fromPort: fromPort, to: to, toPort: toPort))
        commit(next)
    }

    public mutating func disconnect(_ to: NodeID, _ toPort: String) {
        var next = snapshot
        next.wires = next.wires.filter { !($0.to == to && $0.toPort == toPort) }
        if next != snapshot { commit(next) }
    }

    /// Disconnect one specific wire (used on multi-wire sockets when deleting a single connection).
    public mutating func disconnect(from: NodeID, _ fromPort: String, to: NodeID, _ toPort: String) {
        var next = snapshot
        next.wires.remove(Wire(from: from, fromPort: fromPort, to: to, toPort: toPort))
        if next != snapshot { commit(next) }
    }

    /// Replace a node's inputs (a shader whose file now names other image inputs). Wires
    /// into inputs that are gone are removed with them.
    public mutating func setInputs(_ id: NodeID, _ ports: [Port]) throws {
        guard snapshot.nodes[id] != nil else { throw GraphError.unknownNode }
        var next = snapshot
        next.nodes[id]!.inputs = ports
        next.wires = next.wires.filter { wire in wire.to != id || ports.contains { $0.name == wire.toPort } }
        if next != snapshot { commit(next) }
    }

    /// Replace a node's outputs (e.g. a `value` or `random` node switching between Float/Vec2/Vec3/Color).
    /// Wires out of removed output ports are removed with them.
    public mutating func setOutputs(_ id: NodeID, _ ports: [Port]) throws {
        guard snapshot.nodes[id] != nil else { throw GraphError.unknownNode }
        var next = snapshot
        next.nodes[id]!.outputs = ports
        next.wires = next.wires.filter { wire in wire.from != id || ports.contains { $0.name == wire.fromPort } }
        if next != snapshot { commit(next) }
    }

    public mutating func setParam(_ id: NodeID, _ name: String, _ value: ParamValue) throws {
        guard snapshot.nodes[id] != nil else { throw GraphError.unknownNode }
        var next = snapshot
        next.nodes[id]!.params[name] = value
        if next != snapshot { commit(next) }
    }
}

extension GraphSnapshot {
    /// `base` if no node has that name yet, otherwise `base` with -2, -3... inserted before
    /// the extension, so a second "clip.mov" becomes "clip-2.mov".
    public func uniqueName(_ base: String) -> String {
        guard node(named: base) != nil else { return base }
        let stem = (base as NSString).deletingPathExtension, ext = (base as NSString).pathExtension
        var n = 2
        func candidate() -> String { ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)" }
        while node(named: candidate()) != nil { n += 1 }
        return candidate()
    }
}
