import Foundation

/// One adjustable setting of a node, as `krm edit` and (later) the inspector see it.
public struct ParamSpec: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case bool
        case number(ClosedRange<Double>)
        case choice([String])
        /// "#RRGGBB" or "#RRGGBBAA"
        case color
        /// Free-form string / expression / URL / table text
        case text
    }
    public var name: String
    public var kind: Kind
    public var summary: String
    /// Heading the setting is listed under in the inspector.
    public var group: String
    /// False for settings that restart something when changed (audio timing): a slider sends
    /// them once, when released, instead of while dragging.
    public var live: Bool
    /// Optional quantization increment (e.g. `1` for integer-only parameters).
    public var step: Double?
    /// True for unbounded parameters (e.g. endless `-∞..+∞` phase) whose slider uses a finite window
    /// while typed values, CLI edits, and MOD ranges remain unclamped.
    public var unbounded: Bool
    /// True for a node's own settings, read from its file's header (spec section 5.5); false
    /// for the ones built into Krama. The inspector lists them apart.
    public var local = false

    public init(_ name: String, _ kind: Kind, _ summary: String, group: String = "Settings", live: Bool = true, step: Double? = nil, unbounded: Bool = false) {
        self.name = name; self.kind = kind; self.summary = summary; self.group = group; self.live = live; self.step = step; self.unbounded = unbounded
    }

    /// Snaps a numeric value to `step` and clamps to the `.number` range (unless `unbounded`).
    public func snapped(_ value: Double) -> Double {
        var v = value
        if let s = step, s > 0 { v = (v / s).rounded() * s }
        if !unbounded, case .number(let r) = kind { v = min(max(v, r.lowerBound), r.upperBound) }
        return v
    }

    /// "fade_in" -> "Fade in".
    public var label: String {
        let words = name.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// What the value may be, in words, for help and error messages.
    public var allowed: String {
        switch kind {
        case .bool: return "true or false"
        case .number(let r): return "a number from \(Self.format(r.lowerBound)) to \(Self.format(r.upperBound))"
        case .choice(let options): return "one of " + options.joined(separator: ", ")
        case .color: return "a colour like #FF8800 or #FF8800FF"
        case .text: return "text"
        }
    }

    /// A value as typed by a person: true/false, on/off, yes/no or 1/0 for a switch; a
    /// number inside the range for a number.
    public func parse(_ text: String) throws -> ParamValue {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        switch kind {
        case .bool:
            if ["true", "on", "yes", "1"].contains(t) { return .bool(true) }
            if ["false", "off", "no", "0"].contains(t) { return .bool(false) }
        case .number(let range):
            if let n = Double(t), n.isFinite, (unbounded || range.contains(n)) { return .float(snapped(n)) }
        case .choice(let options):
            if let match = options.first(where: { $0.lowercased() == t }) { return .string(match) }
        case .color:
            if let c = RGBColor(hex: t) { return .string(c.hex) }
        case .text:
            return .string(text)
        }
        throw ParamError("\(name) must be \(allowed), not '\(text)'")
    }

    static func format(_ n: Double) -> String {
        guard n.isFinite else { return String(n) }
        if n.rounded() == n, abs(n) < 1e15 {
            return String(Int(clampingRounded: n))
        }
        return String(n)
    }
}

public struct ParamError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

