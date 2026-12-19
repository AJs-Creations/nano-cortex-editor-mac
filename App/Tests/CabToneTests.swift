// The level and the filters of a cab are unknown until the pedal has reported them for what plays now; and what the
// assistants are told about edits, saves and the cab (mcp/PROTOCOL.md).
import XCTest
import NanoCore

@MainActor
final class CabToneTests: XCTestCase {
    private typealias Cab = PedalStore.CabValue
    private func result(_ o: AgentBridge.Outcome, _ file: StaticString = #filePath, _ line: UInt = #line) -> JSONValue { switch o { case .success(let v): return v; case .failure(let r): XCTFail(r.message, file: file, line: line); return .null } }
    private func refusal(_ o: AgentBridge.Outcome) -> String { if case .failure(let r) = o { return r.message }; return "" }
    private func library(_ rig: StoreRig) async throws {   // the preset plays a cab straight from the library
        await rig.pedal.mutate { $0.cabSlot = 6 }
        _ = await rig.store.refreshState(); XCTAssertTrue(rig.store.cab.fromLibrary)
    }

    func testTheValuesAreUnknownUntilTheirAnswer() async throws {
        try await StoreRig.with { rig in
            let store = rig.store
            try await rig.until("the cab") { store.cab.loaded }
            await rig.pedal.setLostReplies([96])
            for what in ["another slot", "off and on again", "another preset"] {
                switch what {
                case "another slot": store.selectCab(slot: store.cab.slot == 3 ? 4 : 3)
                case "off and on again": let s = store.cab.slot; store.selectCab(slot: 0); store.selectCab(slot: s)
                default: await store.switchPreset(store.presetIndex + 1)?.value
                }
                XCTAssertEqual(store.cab.known, [], what)
                try await Task.sleep(for: .milliseconds(350)); try await rig.settled(); XCTAssertEqual(store.cab.known, [], what)
                await rig.pedal.setLostReplies([]); _ = await store.refreshState(); try await rig.until("the answer after \(what)") { store.cab.loaded }
                await rig.pedal.setLostReplies([96])
            }
        }
    }
    /// An answer that comes late names no slot: it counts only for the question that is still open.
    func testAnAnswerForTheCabBeforeIsNotUsed() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; try await rig.until("the cab") { store.cab.loaded }
            let from = await rig.sent(); await rig.pedal.setReplyDelay(250); store.refreshCab()
            try await rig.until("the question") { await rig.types(since: from).contains(95) }
            await rig.pedal.setReplyDelay(2); await rig.pedal.mutate { $0.cabLevelDb = -33 }
            let other = store.cab.slot == 3 ? 4 : 3; store.selectCab(slot: other)
            try await Task.sleep(for: .milliseconds(260)); XCTAssertFalse(store.cab.loaded, "the late answer is the other cab's")
            try await rig.until("its own") { store.cab.loaded }; XCTAssertEqual(store.cab.levelDb, -33, accuracy: 0.1); XCTAssertEqual(store.cab.slot, other)
        }
    }
    /// Set here while the answer is on its way: it stays.
    func testAValueSetMeanwhileStays() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, from = await rig.sent(); await rig.pedal.setReplyDelay(150); store.refreshCab()
            try await rig.until("the question") { await rig.types(since: from).contains(95) }
            store.setCabLevel(-11, commit: true); try await Task.sleep(for: .milliseconds(250)); XCTAssertEqual(store.cab.levelDb, -11, accuracy: 0.01)
        }
    }
    func testAnAssistantGetsNullForWhatIsNotKnown() async throws {
        for what in ["off", "library"] {
            try await StoreRig.with { rig in
                if what == "off" { rig.store.selectCab(slot: 0); try await rig.settled() } else { try await library(rig) }
                let cab = result(await rig.call("get_current_preset"))["cab"]
                for k in ["level_db", "high_pass_hz", "low_pass_hz"] { XCTAssertEqual(cab?[k], .null, "\(what), \(k)") }
                if what == "library" {
                    let from = await rig.sent(), why = refusal(await rig.call("set_cab_tone", ["level_db": -20])), sent = await rig.types(since: from)
                    XCTAssertFalse(why.isEmpty); XCTAssertFalse(sent.contains(94), "refused before anything is sent")
                    let set = result(await rig.call("set_cab_tone", ["high_pass_hz": 111]))["cab"]
                    XCTAssertEqual(set?["high_pass_hz"], 111); XCTAssertEqual(set?["level_db"], .null); XCTAssertEqual(set?["low_pass_hz"], .null)
                }
            }
        }
    }
    func testAnAssistantWaitsForTheCabsAnswer() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; await rig.pedal.mutate { $0.cabLevelDb = -18 }
            await rig.pedal.setReplyDelay(200); store.selectCab(slot: store.cab.slot == 3 ? 4 : 3)
            let cab = result(await rig.call("get_current_preset"))["cab"]; XCTAssertEqual(cab?["level_db"], -18)
            let tone = result(await rig.call("apply_tone", ["cab_slot": 2]))["preset"]?["cab"]; XCTAssertEqual(tone?["level_db"], -18)
        }
    }

    /// The answer about the slot that played before comes after the new one was chosen.
    func testTheAnswerAboutAnotherSlotIsNotTaken() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, from = await rig.sent(); await rig.pedal.mutate { $0.cabLevelDb = -5 }
            func asked() async -> Int { await rig.types(since: from).filter { $0 == 95 }.count }
            await rig.pedal.setReplyDelay(120); store.selectCab(slot: 3); try await rig.until("the first question") { await asked() == 1 }
            await rig.pedal.mutate { $0.cabLevelDb = -18 }; await rig.pedal.setReplyDelay(300); store.selectCab(slot: 4); try await rig.until("the second") { await asked() == 2 }
            try await Task.sleep(for: .milliseconds(200)); XCTAssertFalse(store.cab.known.contains(.level))
            try await rig.until("the answer") { store.cab.loaded }; XCTAssertEqual(store.cab.levelDb, -18, accuracy: 0.01)
        }
    }

    /// Two questions about the same slot with an edit between them: the first answer is older than the edit.
    func testOnlyTheNewestAnswerIsTaken() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, from = await rig.sent(); try await rig.until("the cab") { store.cab.loaded }
            func asked() async -> Int { await rig.types(since: from).filter { $0 == 95 }.count }
            await rig.pedal.setReplyDelay(250); store.refreshCab(); try await rig.until("the first question") { await asked() == 1 }
            await rig.pedal.setReplyDelay(2); store.setCabLevel(-11, commit: true); try await rig.until("the edit") { !store.live.edits.waiting }
            await rig.pedal.setReplyDelay(500); store.refreshCab(); try await rig.until("the second") { await asked() == 2 }
            let end = Date() + 0.4; while Date() < end { XCTAssertEqual(store.cab.levelDb, -11, accuracy: 0.01); if store.cab.levelDb > -10.9 { break }; try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(200)); try await rig.settled(); XCTAssertEqual(store.cab.levelDb, -11, accuracy: 0.01)
        }
    }
    func testACabValueThePedalDidNotTakeIsUnknown() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; try await rig.until("the cab") { store.cab.loaded }; rig.gate.fail(94); store.setCabLevel(-11, commit: true)
            try await rig.until("the failure") { !store.live.edits.failed.isEmpty }; XCTAssertFalse(store.cab.known.contains(.level)); XCTAssertTrue(store.cab.known.contains(.highPass))
        }
    }
    /// The library has to be read first; by then another cab plays.
    func testAMicChangeIsOnlyForTheCabItWasMadeFor() async throws {
        try await StoreRig.with { rig in
            let store = rig.store; try await rig.until("the cab") { store.cab.loaded }; let was = await rig.pedal.state.cabMic, slot = store.cab.slot
            store.library = nil; store.cab.libraryIndex = nil; rig.gate.hold(76); let changing = Task { await store.changeCabMic(was == "Ribbon 160" ? "Dynamic 57" : "Ribbon 160", position: 4) }
            try await rig.until("the library") { rig.gate.arrived(76) == 1 }; store.selectCab(slot: slot == 3 ? 4 : 3); rig.gate.open()
            let done = await changing.value; XCTAssertFalse(done); try await rig.settled(); let now = await rig.pedal.state.cabMic; XCTAssertEqual(now, was); XCTAssertFalse(store.live.edits.open)
        }
    }

    // MARK: edits and saves

    /// Two refused calls in a row: the second says the same, not that the editor is busy.
    func testEveryCallSaysThatItsWriteFailed() async throws {
        try await StoreRig.with { rig in
            for i in 1...3 {
                rig.gate.fail(26)
                let why = refusal(i == 1 ? await rig.call("set_gate", ["reduction": 41]) : await rig.call("apply_tone", ["gate": ["reduction": 41]]))
                XCTAssertTrue(why.contains("Not every change reached"), "\(i): \(why)")
            }
        }
    }
    /// A state nobody here asked for (the session's own question) is older than an edit under way.
    func testAStateNobodyAskedForKeepsAnEditUnderWay() async throws {
        for kind in EditKind.all where !["param", "cab", "expression"].contains(where: kind.name.contains) {
            try await StoreRig.with(firmware: kind.firmware) { rig in
                let old = StateDump.parse(StateEncoder.dump(await rig.pedal.state, withLists: false))
                rig.gate.hold(kind.type); kind.make(rig.store)
                await rig.store.applyState(old, presetLoad: false, asked: 0); rig.gate.open()
                try await rig.until("\(kind.name): shown again") { kind.shown(rig.store) }; try await rig.settled()
                try await Task.sleep(for: .milliseconds(50)); try await rig.settled(); XCTAssertTrue(kind.shown(rig.store), kind.name)
                let now = await rig.pedal.state; XCTAssertTrue(kind.on(now), kind.name)
            }
        }
    }

    func testAnEditThePedalDidNotTakeIsReadAgainBeforeAnAnswer() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, was = store.amp[.gain]!; rig.gate.fail(26); store.setAmp(.gain, was == 77 ? 78 : 77, commit: true)
            try await rig.until("the failure") { !store.live.edits.failed.isEmpty }
            let amp = result(await rig.call("get_current_preset"))["amp"]; XCTAssertEqual(amp?["gain"], .number(MCPToneState.knob(was))); XCTAssertTrue(store.live.edits.failed.isEmpty)
        }
    }
    func testAnAssistantsSaveIsForThePresetTheDialogNames() async throws {
        for moves in [false, true] {
            try await StoreRig.with { rig in
                let store = rig.store; store.setAmp(.gain, 77, commit: true); try await rig.settled()
                let saving = Task { await rig.call("save") }; try await rig.until("the dialog") { store.agentPrompt != nil }
                if moves { await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading } }
                store.answerAgentPrompt(true); let r = await saving.value, n = await rig.saves()
                XCTAssertEqual(n, moves ? 0 : 1); if moves { XCTAssertTrue(refusal(r).contains("was not saved"), refusal(r)) } else { XCTAssertEqual(result(r)["saved"], true) }
            }
        }
    }
    func testSaveAsAnswersThatItWasSent() async throws {
        try await StoreRig.with { rig in
            let store = rig.store, saving = Task { await rig.call("save_as", ["name": "From outside", "number": 40]) }
            try await rig.until("the sheet") { store.saveAsOpen }
            let why = await store.saveAs(index: 39, name: "From outside"); XCTAssertNil(why)
            let r = result(await saving.value); XCTAssertEqual(r["sent"], true); XCTAssertNil(r["saved"]); XCTAssertEqual(r["number"], 40)
        }
    }
    func testTheMicIsOnlyChangedForTheCabTheDialogNames() async throws {
        for change in ["nothing", "a footswitch", "another slot", "a failed write"] {
            try await StoreRig.with { rig in
                let store = rig.store; try await rig.until("the cab") { store.cab.loaded }
                let asking = Task { await rig.call("set_cab_mic", ["mic": "Ribbon 160"]) }; try await rig.until("the dialog") { store.agentPrompt != nil }
                switch change {
                case "a footswitch": await rig.footswitch(9); try await rig.until("preset 10") { store.presetIndex == 9 && !store.loads.loading }
                case "another slot": store.selectCab(slot: store.cab.slot == 3 ? 4 : 3); try await rig.settled()
                case "a failed write": rig.gate.fail(94)
                default: break
                }
                let from = await rig.sent(); store.answerAgentPrompt(true); let r = await asking.value, sent = await rig.types(since: from)
                if change == "nothing" { XCTAssertEqual(result(r)["mic"], "Ribbon 160") } else { XCTAssertTrue(refusal(r).contains("not changed"), "\(change): \(refusal(r))"); XCTAssertFalse(sent.contains(94), change) }
            }
        }
    }
}
