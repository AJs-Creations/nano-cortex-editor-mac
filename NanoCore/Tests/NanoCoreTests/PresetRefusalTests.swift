// Preset changes the pedal refuses (firmware 2.3.0, hardware 2026-12-22): field 9 = 2 or 3 is answered without field 4 and the
// pedal stays where it is; with field 9 = 4 the same presets load.
import XCTest
@testable import NanoCore

final class PresetRefusalTests: XCTestCase {
    private static let refused = "06 C0 08 01 1E 00 00 00", accepted = "08 C0 08 01 20 01 1E 00 00 00"
    private static func change(_ preset: String, field9: String) -> [UInt8] {
        let unchanged = "FF FF FF FF FF FF FF FF FF 01"
        return Fixtures.bytes("36 C0 18 00 20 \(preset) 28 \(unchanged) 30 \(unchanged) 38 \(unchanged) 40 \(unchanged) 48 \(field9) 1D 00 00 00")
    }
    /// The pedal of the recording: on preset 27, IA 15, IB 2, IIA 8, IIB 16.
    private func pedal() async -> FakePedal {
        let p = FakePedal()
        await p.mutate { $0.footswitch = Footswitches(ia: 14, ib: 1, iia: 7, iib: 15); $0.presetIndex = 26 }
        return p
    }

    func testTheFakePedalAnswersAsRecorded() async throws {
        let p = await pedal(); var answers = p.subscribe().makeAsyncIterator()
        for (preset, field9, answer, on) in [("07", "02", Self.refused, 26), ("07", "04", Self.accepted, 7), ("0F", "03", Self.refused, 7), ("0F", "04", Self.accepted, 15), ("1A", "04", Self.accepted, 26)] {
            try await p.write(Self.change(preset, field9: field9))
            var heard = await answers.next()
            while let h = heard, Frame.type(of: h) != 30 { heard = await answers.next() }
            XCTAssertEqual(heard, Fixtures.bytes(answer), "\(preset) with 9:\(field9)")
            let now = await p.state.presetIndex; XCTAssertEqual(now, on)
        }
    }

    func testPresetsOnIIAAndIIBAreLoadedWithField9Of4() async throws {
        let p = await pedal(), session = Session(transport: p); _ = try await session.connect()
        for (index, preset, field9) in [(7, "07", "04"), (15, "0F", "04"), (14, "0E", "00"), (1, "01", "01"), (26, "1A", "04")] {
            let st = try await session.selectPreset(index: index); XCTAssertEqual(st.presetIndex, index); XCTAssertFalse(st.dirty)
            let sent = await p.writes.last { Frame.type(of: $0) == 29 }; XCTAssertEqual(sent, Self.change(preset, field9: field9), "preset \(index + 1)")
        }
    }

    func testARefusalIsAnErrorThatNamesBothPresets() async throws {
        let p = await pedal(), session = Session(transport: p), log = LogLines(); _ = try await session.connect()
        let listening = Task { for await e in session.events { if case .log(let s) = e { log.add(s) } } }; defer { listening.cancel() }
        var h = FakePedal.Hooks(); h.refusePresetLoads = [7]; await p.setHooks(h)
        do { _ = try await session.selectPreset(index: 7); XCTFail("it was refused") }
        catch {
            let text = "\(error)"; XCTAssertTrue(text.contains("refused") && text.contains("preset 8") && text.contains("preset 27"), text)
            if case TransportError.timeout = error { XCTFail("not a timeout") }
            if case TransportError.notSent = error { XCTFail("it went out") }
        }
        let end = Date() + 2; while Date() < end, !log.text.contains("refused") { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(log.text.contains("preset 8") && log.text.contains("preset 27"), log.text)
        // The state read after it settles which preset is loaded: edits go out again, and the next change works.
        let edited = await session.setAmp(.gain, 99); XCTAssertTrue(edited)
        await p.setHooks(FakePedal.Hooks())
        let st = try await session.selectPreset(index: 7); XCTAssertEqual(st.presetIndex, 7)
    }

    /// The state read after a refusal is the only one that says there are unsaved edits: the error carries it.
    func testARefusalSaysWhetherThereAreUnsavedEdits() async throws {
        let p = await pedal(), session = Session(transport: p); _ = try await session.connect()
        for (dirty, dropped) in [(true, false), (false, false), (true, true)] {
            await p.mutate { $0.dirty = dirty }
            var h = FakePedal.Hooks(); h.refusePresetLoads = [7]; h.dropStateReads = dropped; await p.setHooks(h)
            do { _ = try await session.selectPreset(index: 7, timeout: 0.5); XCTFail("it was refused") }
            catch { XCTAssertEqual(error as? PresetRefused, PresetRefused(requested: 7, reported: dropped ? nil : 26, dirty: dropped ? nil : dirty)) }
        }
    }

    /// The state cannot be read after a refusal either: still a refusal, and no edit goes out until a state has come.
    func testARefusalWithoutAStateIsStillOne() async throws {
        let p = await pedal(), session = Session(transport: p); _ = try await session.connect()
        var h = FakePedal.Hooks(); h.refusePresetLoads = [7]; h.dropStateReads = true; await p.setHooks(h)
        do { _ = try await session.selectPreset(index: 7, timeout: 0.3); XCTFail("it was refused") }
        catch { XCTAssertTrue("\(error)".contains("refused"), "\(error)") }
        let edited = await session.setAmp(.gain, 99); XCTAssertFalse(edited)
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock(); private var lines: [String] = []
    func add(_ s: String) { lock.withLock { lines.append(s) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}
