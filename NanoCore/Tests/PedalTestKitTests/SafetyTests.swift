import XCTest
import NanoCore
@testable import PedalTestKit

/// What may and may not leave the Mac, and when a run stops.
final class SafetyTests: XCTestCase {
    private func state(preset: Int, pre1On: Bool = false) -> [UInt8] {
        var s = Bench.state(); s.presetIndex = preset; s.fxOn[.pre1] = pre1On
        return StateEncoder.dump(s, withLists: false)
    }
    private func settings(muted: Bool) -> [UInt8] { var s = Bench.state(); s.muteOutputs = muted; return StateEncoder.settings(s) }
    /// A guard that has seen the pedal: test preset 63 (index 62) released, the output muted, `preset` loaded.
    private func ready(preset: Int = 62, pre1On: Bool = false, muted: Bool = true, armed: Bool = true) -> SafetyGuard {
        let g = SafetyGuard()
        g.arm(testPresets: [62: "KIT TEST 63"])
        _ = g.clear(tx: Writes.settingsRequest); g.observe(rx: 66, settings(muted: true))
        XCTAssertNil(g.clear(tx: Messages.presetChange(index: preset))); g.observe(rx: 30, [0x08, 0x01])
        if !armed { return fresh(preset: preset, pre1On: pre1On, muted: muted) }
        _ = g.clear(tx: Writes.settingsRequest); g.observe(rx: 66, settings(muted: muted))
        _ = g.clear(tx: Writes.stateRequest); g.observe(rx: 2, state(preset: preset, pre1On: pre1On))
        if muted { XCTAssertNil(g.violation) }
        return g
    }
    /// The same before the run is released: the pedal has been read, nothing loaded.
    private func fresh(preset: Int, pre1On: Bool, muted: Bool) -> SafetyGuard {
        let g = SafetyGuard()
        _ = g.clear(tx: Writes.settingsRequest); g.observe(rx: 66, settings(muted: muted))
        _ = g.clear(tx: Writes.stateRequest); g.observe(rx: 2, state(preset: preset, pre1On: pre1On))
        return g
    }
    private let edits: [(String, [UInt8])] = [
        ("amp", Writes.amp(.gain, 90)), ("gate value", Writes.gateReduction(percent: 20)), ("gate", Writes.gateEnabled(true)), ("effect on", Writes.fxEnabled(.pre1, true)),
        ("effect", Writes.fxModel(.pre1, id: [0x1B])), ("parameter", Writes.fxParam(.pre1, index: 0, normalized: 0.5)), ("capture slot", Writes.captureSelect(slot: 3)),
        ("cab slot", Writes.cabSelect(slot: 2)), ("cab level", Writes.cabLevel(db: -10)), ("expression", Writes.expressionSave(index: 62, ExpressionAssignments())), ("save", Writes.save(index: 62, name: "KIT TEST 63")),
    ]

    func testEditsGoOnlyToALoadedTestPresetWithTheOutputMuted() {
        for (what, frame) in edits {
            XCTAssertNil(ready().clear(tx: frame), "\(what) on the test preset")
            XCTAssertNotNil(ready(armed: false).clear(tx: frame), "\(what) before the snapshot and the backup question")
            XCTAssertNotNil(ready(muted: false).clear(tx: frame), "\(what) with the output not muted")
            XCTAssertNotNil(ready(preset: 5).clear(tx: frame), "\(what) while one of the owner's presets is loaded")
            let g = ready(); XCTAssertNil(g.clear(tx: Messages.presetChange(index: 62)))
            XCTAssertNotNil(g.clear(tx: frame), "\(what) before the pedal has said which preset is loaded")
            let m = ready(); XCTAssertNil(m.clear(tx: Writes.monitoring(.outputs, on: true)))
            XCTAssertNotNil(m.clear(tx: frame), "\(what) before the mute was read back")
        }
    }

    /// The messages don't say which preset they are for: each needs the pedal's word, after the last one, that the preset
    /// the kit loaded is still the one that is loaded.
    func testEveryWriteNeedsItsOwnLookAtTheLoadedPreset() {
        for (what, frame) in edits {
            let g = ready(); XCTAssertNil(g.clear(tx: frame), what)
            XCTAssertNotNil(g.clear(tx: frame), "\(what): a second one without asking")
            _ = g.clear(tx: Writes.stateRequest); g.observe(rx: 2, state(preset: 62))
            XCTAssertNil(g.violation); XCTAssertNil(g.clear(tx: frame), "\(what): asked again")
            _ = g.clear(tx: Writes.stateRequest); g.observe(rx: 2, state(preset: 7))
            XCTAssertNotNil(g.violation, what); XCTAssertNotNil(g.clear(tx: frame), "\(what): somebody loaded preset 8")
        }
        // Another released test preset is still the wrong one.
        let g = ready(); g.arm(testPresets: [62: "KIT TEST 63", 61: "KIT TEST 62"])
        _ = g.clear(tx: Writes.stateRequest); g.observe(rx: 2, state(preset: 61))
        XCTAssertNotNil(g.violation); XCTAssertNotNil(g.clear(tx: Writes.amp(.gain, 90)))
        // Emptying a test preset needs it too.
        let d = ready(preset: 5); XCTAssertNil(d.clear(tx: Writes.deletePreset(index: 62))); XCTAssertNotNil(d.clear(tx: Writes.deletePreset(index: 62)))
    }

    /// With the output already muted by the owner, only the missing release holds a preset load or a mute write back.
    func testNothingButReadsBeforeTheRunIsReleased() {
        for (what, frame) in [("load", Messages.presetChange(index: 62)), ("mute", Writes.monitoring(.outputs, on: true)), ("unmute", Writes.monitoring(.outputs, on: false))] {
            XCTAssertNotNil(ready(armed: false).clear(tx: frame), what)
            XCTAssertNil(ready().clear(tx: frame), "\(what), released")
        }
        for read in [Writes.metadataRequest, Writes.stateRequest, Writes.settingsRequest, Writes.libraryRequest, Writes.expressionRead(index: 3), Writes.captureDetails(slot: 1)] {
            XCTAssertNil(ready(armed: false).clear(tx: read))
        }
    }

    func testNothingElseEverGoesOut() {
        let never: [(String, [UInt8])] = [
            ("save over a preset in use", Writes.save(index: 3, name: "KIT TEST 63")), ("save under another name", Writes.save(index: 62, name: "Mine")),
            ("empty a preset in use", Writes.deletePreset(index: 3)), ("empty the loaded preset", Writes.deletePreset(index: 62)),
            ("rename", Messages.renamePreset(index: 62, name: "X")), ("reorder", PresetMove.frame(from: 62, to: 3)),
            ("assign a footswitch", Writes.assignFootswitch(slot: .ia, presetIndex: 62)), ("cab mic", Writes.cabMicPosition(libraryIndex: 0, cabName: "412 V30", mic: "Ribbon 160", position: 2)),
            ("load a capture into a slot", Writes.loadLibraryCapture(slot: 1, factory: true, index: 0, name: "x")), ("load a cab into a slot", Writes.loadLibraryCab(slot: 1, factory: true, index: 0, name: "x")),
            ("mute the input", Writes.monitoring(.input, on: true)), ("LED and USB volume", Writes.deviceSettings(brightness: 10, usbVolumeDb: 0)),
            ("tempo", Writes.tempo(bpm: 120, live: true)), ("tuner", Messages.tunerMode(on: true)), ("expression of another preset", Writes.expressionSave(index: 4, ExpressionAssignments())),
            ("part of an upload", [0xF2, 0x41] + [UInt8](repeating: 0, count: 242)),
        ]
        for (what, frame) in never { XCTAssertNotNil(ready(preset: 62, pre1On: true).clear(tx: frame), what) }
    }

    func testAnEffectIsReadOnlyAfterThePedalSaidItIsOn() {
        let read = Writes.fxParamRefresh(.pre1)
        XCTAssertNotNil(ready(pre1On: false).clear(tx: read), "off")
        XCTAssertNil(ready(pre1On: true).clear(tx: read), "on")
        let g = ready(pre1On: false)
        XCTAssertNil(g.clear(tx: Writes.fxEnabled(.pre1, true)))
        XCTAssertNotNil(g.clear(tx: read), "switched on, not confirmed")
        XCTAssertNil(g.clear(tx: Writes.stateRequest)); g.observe(rx: 2, state(preset: 62, pre1On: true))
        XCTAssertNil(g.clear(tx: read), "confirmed by a state read")
        XCTAssertNil(g.clear(tx: Messages.presetChange(index: 62)))
        XCTAssertNotNil(g.clear(tx: read), "another load makes it unknown again")
        XCTAssertNotNil(ready(pre1On: true).clear(tx: Writes.fxParamRefresh(.pre2)), "an effect slot with nothing in it")
    }

    func testTheFirstThingNobodyAskedForIsNoticed() {
        let cases: [(String, UInt32, [UInt8])] = [
            ("a footswitch press", 29, [0x08, 0x01, 0x20, 0x02]), ("a knob", 26, FakePedalReport.knob), ("an effect switched on the pedal", 31, [0x08, 0x01, 0x18, 0x04, 0x20, 0x01]),
            ("a reply to nothing", 4, [0x20, 0x01]), ("an unknown message", 27, [0x08, 0x01]), ("the mute gone", 66, settings(muted: false)),
        ]
        for (what, type, body) in cases { let g = ready(); g.observe(rx: type, body); XCTAssertNotNil(g.violation, what) }
        for (what, type, body) in [("the edited mark", UInt32(115), [UInt8(0x08), 1, 0x18, 1]), ("a bare notice", 31, [0x08, 0x01]), ("the notice of an expression read", 64, [0x08, 0x01, 0x18, 0x02])] {
            let g = ready(); g.observe(rx: type, body); XCTAssertNil(g.violation, what)
        }
    }
    private enum FakePedalReport { static let knob: [UInt8] = [0x08, 0x01, 0x18, 0x01, 0x20, 0x40, 0x30, 0x01] }

    // MARK: runs that must not start, or must stop

    private let reads: Set<UInt32> = [1, 17, 60, 65, 76, 95, 137]

    func testNothingIsWrittenUntilTheSnapshotIsSavedAndEveryQuestionIsAnswered() async throws {
        for refuse in ["Does a fresh backup exist?", "HP OUT", "May it?"] {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            bench.person.refuse = [refuse]
            let before = await bench.image(), link = TestLink(bench.pedal)
            let result = try await bench.runner(link).run(HardwareTest.find("empty")!)
            XCTAssertNotNil(result.stopped, refuse)
            XCTAssertTrue(link.types.isSubset(of: reads), "\(refuse): only reads, got \(link.types)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: result.folder.appendingPathComponent("snapshot.json").path))
            XCTAssertTrue(RunStore.unfinished(in: bench.root).isEmpty, "nothing to put back, so the next run may start")
            let after = await bench.image(); XCTAssertEqual(after, before)
        }
    }

    func testAPedalThatRefusesTheMuteStopsTheRun() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        var hooks = FakePedal.Hooks(); hooks.refuseSettings = true; await bench.pedal.setHooks(hooks)
        bench.person.refuse = ["without the mute"]
        let before = await bench.image(), link = TestLink(bench.pedal)
        let result = try await bench.runner(link).run(HardwareTest.find("empty")!)
        XCTAssertNotNil(result.stopped)
        XCTAssertTrue(link.types.isSubset(of: reads.union([67])), "no preset is loaded and nothing edited: \(link.types)")
        let after = await bench.image(); XCTAssertEqual(after, before)
    }

    func testUnsavedEditsStopTheRun() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        await bench.pedal.turnOnPedal(.amp(.gain), raw: 99)
        let before = await bench.image(), link = TestLink(bench.pedal)
        let result = try await bench.runner(link).run(HardwareTest.find("gate")!)
        XCTAssertNotNil(result.stopped)
        XCTAssertTrue(link.types.isSubset(of: reads))
        let after = await bench.image(); XCTAssertEqual(after, before, "the owner's edits are still there")
    }

    func testTestPresetsAreEmptyNotLoadedAndNotOnAFootswitch() async throws {
        var s = Bench.state(); s.footswitch.iib = 63
        for (wanted, fine) in [([3, 62], false), ([62, 63], false), ([40, 41], true)] {
            let bench = Bench(s); await bench.quick(); defer { bench.clean() }
            var o = bench.options; o.testPresets = wanted
            let link = TestLink(bench.pedal)
            let result = try await KitRunner(connector: link, person: bench.person, options: o).run(HardwareTest.find("empty")!)
            XCTAssertEqual(result.stopped == nil, fine, "\(wanted)")
            if !fine { XCTAssertTrue(link.types.isSubset(of: reads)) }
        }
    }

    /// A footswitch pressed, a silent pedal: the test stops at once and the pedal is put back.
    func testSomethingUnexpectedStopsTheTestAndThePedalIsPutBack() async throws {
        for what in ["footswitch", "silence"] {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            let before = await bench.image(), link = TestLink(bench.pedal), pedal = bench.pedal
            link.onWrite = { n in
                guard n == 60 else { return }
                Task {
                    if what == "footswitch" { await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 2).int(6, 2).int(7, 6).int(8, 14).build()) }
                    else { var h = FakePedal.Hooks(); h.dropStateReads = true; await pedal.setHooks(h); try? await Task.sleep(for: .milliseconds(5500)); await pedal.setHooks(.init()) }
                }
            }
            let result = try await bench.runner(link).run(HardwareTest.find("expression")!)
            guard case .unexpected? = result.stopped else { XCTFail("\(what): \(String(describing: result.stopped))"); continue }
            XCTAssertTrue(result.restored, "\(what): \(bench.person.said.suffix(5))")
            let after = await bench.image(); XCTAssertEqual(after, before, what)
        }
    }

    private actor Intruder {
        private var looks = 0, editing = false, pressed = false
        private(set) var landed: [UInt32] = [], done = false
        /// True when the preset changes now: at the n-th state read after the first edit.
        func saw(_ bytes: [UInt8], at n: Int) -> Bool {
            let type = Frame.type(of: bytes) ?? 0
            if pressed {
                if type == 29 { done = true }                                        // the restore loads its own preset
                if !done, SafetyGuard.presetWrites.contains(type) { landed.append(type) }
                return false
            }
            if SafetyGuard.presetWrites.contains(type) { editing = true }
            guard editing, type == 1 else { return false }
            looks += 1
            if looks == n { pressed = true }
            return pressed
        }
        var happened: Bool { pressed }
    }
    /// Somebody loads another preset in the middle of a test, at every moment the kit looks, with and without the pedal
    /// saying so: nothing is written to that preset, the test stops, the pedal is put back.
    func testAFootswitchPressNeverGetsAnEdit() async throws {
        for reported in [false, true] {
            var n = 0, stops = 0
            while true {
                n += 1
                let bench = Bench(); await bench.quick(); defer { bench.clean() }
                let before = await bench.image(), link = TestLink(bench.pedal), pedal = bench.pedal, intruder = Intruder(), at = n
                link.beforeWrite = { bytes in
                    guard await intruder.saw(bytes, at: at) else { return }
                    await pedal.pressFootswitch(to: 7, report: reported)
                }
                let result = try await bench.runner(link).run(HardwareTest.find("expression")!)
                guard await intruder.happened else { break }
                let landed = await intruder.landed
                XCTAssertEqual(landed, [], "look \(n), reported \(reported)")
                if case .unexpected? = result.stopped { stops += 1 }
                XCTAssertTrue(result.restored, "look \(n), reported \(reported): \(bench.person.said.suffix(5))")
                let after = await bench.image(); XCTAssertEqual(after, before, "look \(n), reported \(reported)")
            }
            XCTAssertGreaterThan(stops, 20, "the kit looks before every edit of the test")
        }
    }

    /// Ctrl-C at every write of a short test.
    func testCtrlCAtAnyMomentPutsThePedalBack() async throws {
        for n in 1...60 {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            let before = await bench.image(), link = TestLink(bench.pedal), stop = Interrupt()
            link.onWrite = { if $0 == n { stop.request() } }
            let result = try await bench.runner(link, interrupt: stop).run(HardwareTest.find("empty")!)
            XCTAssertTrue(result.restored, "at \(n): \(bench.person.said.suffix(5))")
            let after = await bench.image(); XCTAssertEqual(after, before, "at \(n)")
        }
    }

    // MARK: the restore itself

    private func cutOff(_ bench: Bench, at n: Int) async throws -> (TestLink, RunStore) {
        let link = TestLink(bench.pedal, cuts: [n], staysAway: true)
        let result = try await bench.runner(link).run(HardwareTest.find("empty")!)
        XCTAssertNil(result.differences); XCTAssertFalse(result.restored)
        link.backInReach()
        return (link, try XCTUnwrap(RunStore.unfinished(in: bench.root).first))
    }
    /// The number of the write that saves the test preset.
    private func writeOfTheSave() async throws -> Int {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        _ = try await bench.runner(TestLink(bench.pedal)).run(HardwareTest.find("empty")!)
        let writes = await bench.pedal.writes
        return try XCTUnwrap(writes.firstIndex { Frame.type(of: $0) == 3 }) + 1
    }

    func testAnUnfinishedRunBlocksTheNextOne() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        let (link, run) = try await cutOff(bench, at: 30)
        do { _ = try await bench.runner(link).run(HardwareTest.find("gate")!); XCTFail("must not start") } catch KitError.stopped(let why) { XCTAssertTrue(why.contains("restore")) }
        let again = try await bench.runner(link).resumeRestore(run)
        XCTAssertTrue(again.restored)
        _ = try await bench.runner(link).run(HardwareTest.find("empty")!)
    }

    func testARestoreNeverRunsOnAnotherPedal() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        let (link, run) = try await cutOff(bench, at: try await writeOfTheSave() + 1)
        await bench.pedal.mutate { $0.deviceId = "pedal-b" }
        let before = await bench.pedal.writes.count
        let result = try await bench.runner(link).resumeRestore(run)
        XCTAssertFalse(result.restored)
        let sent = await bench.pedal.writes.dropFirst(before).compactMap { Frame.type(of: $0) }
        XCTAssertTrue(Set(sent).isSubset(of: [1]), "\(sent)")
    }

    /// Between the crash and the restore the owner stored a preset of their own in the slot: it is theirs.
    func testAPresetTheKitDidNotNameIsLeftAloneUnlessTheOwnerAgrees() async throws {
        let save = try await writeOfTheSave()
        for agrees in [false, true] {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            let (link, run) = try await cutOff(bench, at: save + 1)
            await bench.pedal.mutate { $0.presetNames[63] = "Sunday" }
            bench.person.refuse = agrees ? [] : ["Empty it?"]
            let result = try await bench.runner(link).resumeRestore(run)
            let name = await bench.pedal.state.presetNames[63]
            XCTAssertEqual(name, agrees ? "" : "Sunday")
            XCTAssertEqual(result.restored, agrees)
            if !agrees { XCTAssertTrue(result.differences?.contains { $0.description.contains("preset 64") } == true, "and it is reported") }
        }
    }

    /// The comparison at the end sees what changed elsewhere, and prints it.
    func testEveryDifferenceIsReported() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        let pedal = bench.pedal, link = TestLink(pedal)
        link.onWrite = { n in if n == 40 { Task { await pedal.mutate { $0.presetNames[3] = "Changed"; $0.captureNames[7] = "Other"; $0.footswitch.iia = 9; $0.ledBrightness = 7; $0.irNames[2] = "Other IR" } } } }
        let result = try await bench.runner(link).run(HardwareTest.find("empty")!)
        XCTAssertFalse(result.restored)
        let text = (result.differences ?? []).map(\.description).joined(separator: "\n")
        for part in ["preset 4 (list)", "\"Changed\"", "capture slot 8", "footswitch IIA: was 6, is now 9", "LED brightness: was 153, is now 7", "cab slot 3 (list)"] { XCTAssertTrue(text.contains(part), "\(part) in\n\(text)") }
        XCTAssertEqual(RunStore.unfinished(in: bench.root).count, 1, "stays open")
    }

    func testWhatOnlyTheOperatorCanPutBackStaysOpenUntilConfirmed() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        bench.person.refuse = ["Is that done?"]
        let link = TestLink(bench.pedal)
        let result = try await bench.runner(link).run(HardwareTest.find("phase-midi")!)
        XCTAssertEqual(result.byHand.count, 2); XCTAssertFalse(result.restored)
        let run = try XCTUnwrap(RunStore.unfinished(in: bench.root).first)
        bench.person.refuse = []
        let again = try await bench.runner(link).resumeRestore(run)
        XCTAssertTrue(again.restored)
    }

    // MARK: the log

    func testTheLogHoldsEveryPacketInBothDirections() async throws {
        let bench = Bench(); await bench.quick(); defer { bench.clean() }
        let result = try await bench.runner(TestLink(bench.pedal)).run(HardwareTest.find("expression")!)
        let lines = try String(contentsOf: result.folder.appendingPathComponent("packets.log"), encoding: .utf8).split(separator: "\n")
        let sent = lines.filter { $0.contains("  TX  ") }.compactMap { $0.components(separatedBy: "  |  ").last }
        let writes = await bench.pedal.writes
        XCTAssertEqual(sent, writes.map(Hex.text))
        XCTAssertGreaterThanOrEqual(lines.filter { $0.contains("  RX  ") }.count, sent.count / 3)
        XCTAssertTrue(lines.filter { $0.contains("REFUSED") }.isEmpty)
    }

    func testTheMuteAfterAPowerCycleIsReportedAndSetAgain() async throws {
        for survives in [true, false] {
            let bench = Bench(); await bench.quick(); defer { bench.clean() }
            bench.person.muteSurvivesPowerCycle = survives
            let result = try await bench.runner(TestLink(bench.pedal)).run(HardwareTest.find("roundtrip")!)
            XCTAssertNil(result.stopped); XCTAssertTrue(result.restored)
            XCTAssertTrue(result.findings.contains { $0.text == "Mute Guitar Output \(survives ? "survived" : "did not survive") the power cycle" })
        }
    }
    func testTheRoundTripCoversEveryEffectCategoryHallAndGraphic9() {
        let used = Tone.rounds.flatMap { $0.map { (slot, name) in Models.list(for: slot.rawValue).first { $0.name == name }! } }
        let categories = Set(Slot.allCases.flatMap { Models.list(for: $0.rawValue).map(\.category) }).subtracting(["Bypass"])
        XCTAssertEqual(Set(used.map(\.category)), categories)
        XCTAssertTrue(Set(used.map(\.name)).isSuperset(of: ["Hall", "Graphic 9"]))
    }
}
