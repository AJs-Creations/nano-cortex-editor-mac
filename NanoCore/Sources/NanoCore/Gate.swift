// The gate reduction as the pedal holds it: state field 53, an f32 of 0–1 (a type-26 control 11 carries the same value
// as raw 0–255). This editor, like upstream, shows raw 108–208 as 0–100 %. The official app also writes values below
// that range (53–82 in the 2026-10-09 trace), so the true scale is open (DECISIONS #50): a value outside the range we
// know keeps its raw value and has no percentage. It is never replaced by another number. Same rules as the Electron edition.

import Foundation

public struct GateReduction: Equatable, Sendable {
    /// 0–1, exactly as the pedal sent it; nil when a state dump didn't report it.
    public var value: Float?

    public init(value: Float?) { self.value = value }
    /// Field 53 of a state dump. Protobuf leaves a zero out, so without it the value is 0 when a later field is there;
    /// a dump that ends before it says nothing about the gate.
    init(state f: ProtoFields) {
        if let field = f.first(53) { value = field.float32 } else { value = f.fields.keys.contains { $0 > 53 } ? 0 : nil }
    }
    /// The 0–255 value of a type-26 message.
    public init(raw: Int) { value = Float(raw) / 255 }
    /// What the editor writes for a percentage (`Writes.gateReduction`).
    public init(percent: Int) { self.init(raw: max(0, min(100, percent)) + Self.percentOffset) }

    static let percentOffset = 108

    /// 0–100 inside the range we know; nil outside it.
    public var percent: Int? {
        guard let value else { return nil }
        let raw = (value * 255).rounded()
        guard raw.isFinite, raw >= Float(Self.percentOffset), raw <= Float(Self.percentOffset + 100) else { return nil }
        return Int(raw) - Self.percentOffset
    }
    /// "50%", or "raw 82" outside the range we know (one decimal when the value lies between two steps).
    public var text: String {
        if let percent { return "\(percent)%" }
        return rawText.map { "raw " + $0 } ?? "unknown"
    }
    private var rawText: String? {
        guard let value else { return nil }
        let raw = (Double(value) * 2550).rounded() / 10
        return raw == raw.rounded() ? String(format: "%.0f", raw) : String(format: "%.1f", raw)
    }
    /// The gate card's second line, about 14 characters wide.
    public var cardText: String { percent.map { "Reduction \($0)%" } ?? rawText.map { "Raw value \($0)" } ?? "Not reported" }
    /// What was typed into the knob's value field: "40" or "40%". nil (nothing is sent) for anything that is no number,
    /// so opening the field on "raw 82" and leaving it changes nothing.
    public static func typedPercent(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        return Double(t.hasSuffix("%") ? t.dropLast().trimmingCharacters(in: .whitespaces) : t).flatMap { $0.isFinite ? $0 : nil }
    }
    /// Why there is no percentage, for the gate's inspector; nil inside the range we know.
    public var outsideRangeNote: String? {
        guard percent == nil else { return nil }
        guard value != nil else { return "The pedal didn't report its gate value. It plays as it is stored; turning the knob sets a new one." }
        return "The pedal reports a gate value outside the range this editor knows (\(text) of 255), so it can't be shown as a percentage. "
            + "It plays as it is stored; turning the knob replaces it."
    }
}
