import Foundation

// Shared "reject non-finite, clamp, then convert" helpers (audit 2026-11-22, #5–#8, #13).
//
// `Int(x)` traps on NaN, ±inf and |x| > Int.max; `UInt32(x)` also traps on negatives.
// Every Double -> integer conversion of a value that came from an agent, OSC, MIDI,
// a file, or a patch should go through one of these helpers instead.

public enum SafeNumbers {
    /// The largest magnitude that converts to `Int` without trapping on every platform we ship.
    public static let intSafeMagnitude: Double = 9.0e18
}

extension Double {
    /// `self` when finite, otherwise `fallback`.
    @inlinable
    public func finiteOr(_ fallback: Double) -> Double {
        isFinite ? self : fallback
    }

    /// Clamps to `range`; NaN maps to `range.lowerBound`, ±inf to the matching bound.
    @inlinable
    public func clampedFinite(to range: ClosedRange<Double>) -> Double {
        if isNaN { return range.lowerBound }
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

extension Float {
    /// `self` when finite, otherwise `fallback`.
    @inlinable
    public func finiteOr(_ fallback: Float) -> Float {
        isFinite ? self : fallback
    }
}

extension Int {
    /// Rounds `value` and clamps it into `range` without ever trapping.
    /// NaN maps to `nanValue` (default: `range.lowerBound`).
    @inlinable
    public init(clampingRounded value: Double, to range: ClosedRange<Int>, nanValue: Int? = nil) {
        guard !value.isNaN else {
            self = nanValue ?? range.lowerBound
            return
        }
        let lo = Double(range.lowerBound)
        let hi = Double(range.upperBound)
        let r = value.rounded()
        if r <= lo { self = range.lowerBound; return }
        if r >= hi { self = range.upperBound; return }
        self = Int(r)
    }

    /// Rounds `value` and clamps it into the full safe `Int` range without ever trapping.
    /// NaN maps to `nanValue`.
    @inlinable
    public init(clampingRounded value: Double, nanValue: Int = 0) {
        let m = Int(SafeNumbers.intSafeMagnitude)
        self.init(clampingRounded: value, to: -m...m, nanValue: nanValue)
    }

    /// `Int(exactly:)` for a value that must be finite and in `range`; otherwise `nil`.
    @inlinable
    public init?(finiteRounded value: Double, in range: ClosedRange<Int>) {
        guard value.isFinite, abs(value) < SafeNumbers.intSafeMagnitude else { return nil }
        let i = Int(value.rounded())
        guard range.contains(i) else { return nil }
        self = i
    }
}

extension Int32 {
    /// Rounds `value` and clamps it into `Int32` without trapping (NaN -> 0).
    @inlinable
    public init(clampingRounded value: Double) {
        self = Int32(Int(clampingRounded: value, to: Int(Int32.min)...Int(Int32.max)))
    }
}

extension UInt32 {
    /// Rounds `value` and clamps it into `UInt32` without trapping (NaN and negatives -> 0).
    @inlinable
    public init(clampingRounded value: Double) {
        self = UInt32(Int(clampingRounded: value, to: 0...Int(UInt32.max)))
    }
}

extension ClosedRange where Bound == Double {
    /// A finite, ordered range from possibly hostile bounds, or `nil` when either bound is non-finite.
    @inlinable
    public static func finiteOrdered(_ a: Double, _ b: Double) -> ClosedRange<Double>? {
        guard a.isFinite, b.isFinite else { return nil }
        return Swift.min(a, b)...Swift.max(a, b)
    }
}

extension String {
    /// Removes C0 control characters (U+0000–U+001F) and DEL (U+007F), optionally keeping tab.
    public func strippingControlCharacters(keepTab: Bool = false) -> String {
        String(String.UnicodeScalarView(unicodeScalars.filter { s in
            if keepTab && s == "\t" { return true }
            return !(s.value < 0x20 || s.value == 0x7F)
        }))
    }
}
