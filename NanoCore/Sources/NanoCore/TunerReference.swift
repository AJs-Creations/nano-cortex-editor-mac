// The tuner's reference pitch: the frequency of A4 in hertz. The pedal takes it with every "tuner on" (type 127,
// field 5, a float) and reports the one it holds in the state dump (field 46). The editor works in whole hertz from
// 400 to 480, the range of the tuner in DrD85's editor (github.com/DrD85/nano-cortex-editor).
public enum TunerReference {
    /// Concert pitch: what the editor sends until the pedal reports another one or the user sets one.
    public static let standard = 440
    public static let range = 400...480

    /// A typed or stepped value, kept inside the range.
    public static func clamp(_ hz: Int) -> Int { max(range.lowerBound, min(range.upperBound, hz)) }

    /// What the state dump reports, as the editor shows and sends it: whole hertz inside the range. Nil for something
    /// that is no frequency (zero, negative, not a number), so the value shown stays as it is.
    public static func reported(_ hz: Float) -> Int? {
        guard hz.isFinite, hz > 0 else { return nil }
        return clamp(Int(min(hz, Float(range.upperBound)).rounded()))
    }
}
