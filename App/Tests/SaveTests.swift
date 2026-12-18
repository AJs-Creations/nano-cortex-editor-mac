// Save, Save as and the questions that save first, against every kind of edit (DECISIONS #54).
import XCTest
import NanoCore

/// One kind of edit: how it is made, the message that carries it, and whether the pedal has it.
@MainActor
struct EditKind {
    let name: String, type: UInt32
    var firmware = "2.3.0"
    let make: (PedalStore) -> Void
    let on: @Sendable (DemoState) -> Bool
    /// What the editor shows is this edit.
    let shown: (PedalStore) -> Bool

    nonisolated static let chorus = Models.list(for: "post1").first { $0.id != nil && !$0.params.isEmpty }!
    nonisolated static let overdrive = Models.list(for: "pre2").first { $0.id != nil && $0.params.count > 1 && $0.category != "Pitch" }!
    static var all: [EditKind] {
        [
            EditKind(name: "an amp knob", type: 26, make: { $0.setAmp(.gain, 77, commit: true) }, on: { $0.amp[.gain] == 77 }, shown: { $0.amp[.gain] == 77 }),
            EditKind(name: "the capture volume", type: 26, make: { $0.setCaptureVolume(-7, commit: true) }, on: { $0.captureVolumeRaw == Capture.dbToRaw(-7) }, shown: { abs($0.captureVolumeDb + 7) < 0.2 }),
            EditKind(name: "the capture slot", type: 28, make: { $0.setCapture(slot: 7) }, on: { $0.captureSlot == 7 }, shown: { $0.captureSlot == 7 }),
            EditKind(name: "the capture off", type: 28, make: { if $0.captureOn { $0.toggleCapture() } }, on: { $0.captureSlot == 0 }, shown: { !$0.captureOn }),
            EditKind(name: "the gate switch", type: 31, make: { $0.setGate(on: false) }, on: { !$0.gateOn }, shown: { !$0.gateOn }),
            EditKind(name: "the gate amount", type: 26, make: { $0.setGateReduction(13, commit: true) }, on: { $0.gateReduction == 13 }, shown: { $0.gateReduction == 13 }),
            EditKind(name: "an effect's switch", type: 31, make: { $0.setFX(.pre2, on: true) }, on: { $0.fxOn[.pre2] == true }, shown: { $0.blocks[.pre2]?.on == true }),
            EditKind(name: "a value of an effect that is on", type: 99, make: { $0.setFXParam(.pre1, index: 0, value: $0.blocks[.pre1]!.model!.params[0].other, commit: true) },
                     on: { $0.fxParams[.pre1]?.contains { $0 != 0 } == true }, shown: { $0.blocks[.pre1]!.values[0] == $0.blocks[.pre1]!.model!.params[0].other }),
            EditKind(name: "a value of an effect that is off", type: 99, make: { $0.setFXParam(.pre2, index: 0, value: $0.blocks[.pre2]!.model!.params[0].other, commit: true) },
                     on: { $0.fxParams[.pre2] != nil }, shown: { let b = $0.blocks[.pre2]!; return b.values[0] == b.model!.params[0].other && !b.fromSaved }),
            EditKind(name: "an effect", type: 136, make: { $0.setFXModel(.post1, chorus) }, on: { $0.fxModel[.post1] == .some(chorus.id) }, shown: { $0.blocks[.post1]?.model?.name == chorus.name }),
            EditKind(name: "the cab slot", type: 28, make: { $0.selectCab(slot: 3) }, on: { $0.cabSlot == 3 }, shown: { $0.cab.slot == 3 }),
            EditKind(name: "the cab level", type: 94, make: { $0.setCabLevel(-11, commit: true) }, on: { abs($0.cabLevelDb + 11) < 0.1 }, shown: { abs($0.cab.levelDb + 11) < 0.1 }),
            EditKind(name: "the cab's high pass", type: 94, make: { $0.setCabHighPass(222, commit: true) }, on: { abs($0.cabHighPassHz - 222) < 2 }, shown: { abs($0.cab.highPassHz - 222) < 2 }),
            EditKind(name: "the cab's low pass", type: 94, make: { $0.setCabLowPass(5555, commit: true) }, on: { abs($0.cabLowPassHz - 5555) < 9 }, shown: { abs($0.cab.lowPassHz - 5555) < 9 }),
            EditKind(name: "the mic", type: 94, make: { $0.setCabMic("Ribbon 160", position: 5) }, on: { $0.cabMic == "Ribbon 160" }, shown: { $0.cab.mic == "Ribbon 160" }),
            EditKind(name: "an expression assignment", type: 62, make: { var e = ExpressionAssignments(); e.ranges[.bass] = .init(inverted: false, min: 9, max: 99); $0.setExpression(e) },
                     on: { $0.expression[$0.presetIndex]?.ranges[.bass]?.min == 9 }, shown: { $0.expression?.ranges[.bass]?.min == 9 }),
            EditKind(name: "a typed tempo", type: 145, make: { $0.setTempo(143, live: false) }, on: { $0.tempo == 143 }, shown: { $0.presetTempo == 143 }),
            EditKind(name: "a tempo step", type: 145, make: { $0.nudgeTempo(144) }, on: { $0.tempo == 144 }, shown: { $0.presetTempo == 144 }),
            EditKind(name: "a typed tempo before 2.3", type: 145, firmware: "2.2.1", make: { $0.setTempo(143, live: false) }, on: { $0.tempo == 143 }, shown: { $0.presetTempo == 143 }),
            EditKind(name: "a tempo step before 2.3", type: 145, firmware: "2.2.1", make: { $0.nudgeTempo(144) }, on: { $0.tempo == 144 }, shown: { $0.presetTempo == 144 }),
        ]
    }
}
extension ParamDef {
    /// Another value than the default.
    var other: Double { switch meta { case .options(let o)?: defaultValue == 0 ? Double(min(1, o.count - 1)) : 0; case .range(let lo, let hi, _, _, _, _, _)?: defaultValue == lo ? hi : lo; case nil: defaultValue == 0 ? 1 : 0 } }
}

@MainActor
final class SaveTests: XCTestCase {
    /// Made right before Save, before its stop of a preview has come back, or while another edit is still on its way: in all
    /// three it is in what the pedal has saved.
    func testEveryEditMadeBeforeTheSaveGoesOutIsInIt() async throws {
        for kind in EditKind.all { for when in ["just before", "while a preview stops", "behind another edit"] {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                let store = rig.store, what = "\(kind.name), \(when)"
                let ok: Bool
                switch when {
                case "just before": kind.make(store); ok = await store.save().ok
                case "behind another edit":
                    rig.gate.hold(26); store.setAmp(.mid, 33, commit: true)
                    async let saved = store.save()
                    try await rig.until("the knob") { rig.gate.arrived(26) == 1 }
                    kind.make(store); try await Task.sleep(for: .milliseconds(30)); rig.gate.open()
                    ok = await saved.ok
                default:
                    _ = await store.ensureLibrary()
                    let ir = store.library!.factoryIRs[0]
                    let playing = await store.startIRPreview(IRRef(factory: true, index: ir.index, name: ir.name)); XCTAssertTrue(playing)
                    rig.gate.hold(148)
                    async let saved = store.save()
                    try await rig.until("the stop") { rig.gate.arrived(148) == 1 }
                    kind.make(store); rig.gate.open()
                    ok = await saved.ok
                }
                XCTAssertTrue(ok, what)
                let saved = await rig.pedal.saved; XCTAssertTrue(kind.on(saved), "\(what): not in the saved preset")
                try await rig.settled(); XCTAssertTrue(kind.shown(store), "\(what): no longer on screen")
            }
        } }
    }
    /// Made after the save went out, before the pedal has confirmed it: the save is good, but nothing that follows may drop the edit.
    func testAnEditMadeAfterTheSaveWentOutIsKept() async throws {
        for kind in EditKind.all {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                let store = rig.store, before = store.presetIndex
                store.setAmp(.mid, 33, commit: true); try await rig.settled()
                store.selectPreset(before == 4 ? 5 : 4); XCTAssertNotNil(store.pendingPreset, "asked first")
                rig.gate.hold(3)
                store.saveAndSwitch(store.pendingPreset!)
                try await rig.until("the save") { rig.gate.arrived(3) == 1 }
                kind.make(store); rig.gate.open()
                try await rig.until("the result") { !store.saving && store.pendingPreset == nil }
                try await Task.sleep(for: .milliseconds(60)); try await rig.settled()
                XCTAssertEqual(store.presetIndex, before, "\(kind.name): the switch would have dropped it")
                let now = await rig.pedal.state, n = await rig.saves(); XCTAssertTrue(kind.on(now), kind.name); XCTAssertEqual(n, 1, kind.name)
                XCTAssertTrue(store.dirtyForPrompt, "\(kind.name): still unsaved")
            }
        }
    }
    /// The pedal doesn't take an edit: nothing is saved, the editor reads what the pedal has, and then Save works.
    func testAnEditThatFailsIsNeverSavedAsIfItHadArrived() async throws {
        for kind in EditKind.all { for during in [false, true] {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                let store = rig.store, what = "\(kind.name)\(during ? ", while Save waits" : "")"
                rig.gate.fail(kind.type, kind.name.contains("tempo") ? 2 : 1)   // (the tempo takes several messages: one that plays it, one that keeps it)
                let ok: Bool
                if during {
                    rig.gate.hold(95); store.refreshCab()
                    kind.make(store); async let saved = store.save(); try await Task.sleep(for: .milliseconds(20)); rig.gate.open2()
                    ok = await saved.ok
                } else { kind.make(store); ok = await store.save().ok }
                var n = await rig.saves(); XCTAssertFalse(ok, what); XCTAssertEqual(n, 0, what)
                rig.gate.open()
                // As the message says: look at the sound, then save.
                try await rig.until("the read after \(what)") { store.live.edits.failed.isEmpty && !store.live.edits.waiting }
                try await rig.settled()
                XCTAssertFalse(kind.shown(store), "\(what): the screen still shows what the pedal doesn't have")
                let again = await store.save(); n = await rig.saves()
                XCTAssertTrue(again.ok, "\(what): \(again.text)"); XCTAssertEqual(n, 1, what)
                let saved = await rig.pedal.saved; XCTAssertFalse(kind.on(saved), what)
            }
        } }
    }
}
