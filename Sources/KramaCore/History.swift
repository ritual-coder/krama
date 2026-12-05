import Foundation

/// Snapshots of nodes' settings (KRAMA_SPEC.md section 6.7), taken only when asked for
/// (Save snapshot, `krm history --save`). `krm history` and the inspector's History list
/// them and put one back.
///
/// shortcut: kept in memory only, at most `limit`, and without thumbnails or a graph hash.
/// The spec stores them as content-addressed files under the support folder; add that once
/// writing there (beyond config.toml) is agreed.
public struct History: Sendable {
    public struct Entry: Sendable, Equatable {
        /// Counts up from 1 for the whole run; never reused.
        public var number: Int
        public var date: Date
        public var node: String
        /// Why it was taken ("saved"); shown when it has no name.
        public var reason: String
        /// A name given when it was saved; nil for ones taken by themselves.
        public var name: String?
        public var values: [String: ParamValue]
        /// The shader's source when it was taken (nil for other nodes).
        public var source: String?
    }

    public private(set) var entries: [Entry] = []
    public var limit: Int {
        didSet {
            let cap = max(1, limit)
            if entries.count > cap { entries.removeFirst(entries.count - cap) }
        }
    }
    private var next = 1

    public init(limit: Int = 500) { self.limit = limit }

    /// Record a snapshot of `node`. Unless it is named, nothing is added (and nil returned)
    /// when nothing changed since that node's last one.
    @discardableResult
    public mutating func record(node: String, reason: String, values: [String: ParamValue], source: String? = nil,
                                name: String? = nil, date: Date = Date()) -> Entry? {
        if name == nil, let last = entries.last(where: { $0.node == node }), last.values == values, last.source == source { return nil }
        let entry = Entry(number: next, date: date, node: node, reason: reason, name: name, values: values, source: source)
        next += 1
        entries.append(entry)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        return entry
    }

    /// One node's snapshots, newest first.
    public func entries(for node: String) -> [Entry] { entries.filter { $0.node == node }.reversed() }

    public func entry(_ number: Int) -> Entry? { entries.first { $0.number == number } }

    /// Give snapshot `number` a name (nil or "" takes it away); false when there is no such snapshot.
    @discardableResult
    public mutating func rename(_ number: Int, to name: String?) -> Bool {
        guard let i = entries.firstIndex(where: { $0.number == number }) else { return false }
        entries[i].name = name.flatMap { $0.isEmpty ? nil : $0 }
        return true
    }

    /// Delete snapshot `number`; false when there is no such snapshot. Numbers are not reused.
    @discardableResult
    public mutating func remove(_ number: Int) -> Bool {
        guard let i = entries.firstIndex(where: { $0.number == number }) else { return false }
        entries.remove(at: i)
        return true
    }

    /// A node was renamed: its snapshots follow.
    public mutating func renameNode(_ old: String, to new: String) {
        for i in entries.indices where entries[i].node == old { entries[i].node = new }
    }
}
