// Nothing that goes by the preset list opens or goes out before that list and the current preset have been read on this
// connection (DECISIONS #57): without it every preset looks empty.
import XCTest
import NanoCore

@MainActor
final class PresetListTests: XCTestCase {
    /// The writes that go by the list: save, footswitch or preset change, delete, rename, move.
    private static let byTheList: Set<UInt32> = [3, 29, 50, 111, 143]
    private func refusal(_ o: AgentBridge.Outcome) -> String { if case .failure(let r) = o { return r.message }; return "" }
    private func store() -> PedalStore { PedalStore(logFile: FileManager.default.temporaryDirectory.appending(path: "nano-list-\(UUID().uuidString)/activity.log")) }
    private func bridge(_ s: PedalStore) throws -> AgentBridge {
        let contract = try XCTUnwrap(Bundle(for: StoreRig.self).url(forResource: "tools", withExtension: "json"))
        return AgentBridge(store: s, cloud: CloudController(offline: true), contract: try MCPContract(data: Data(contentsOf: contract)))
    }
    private func until(_ what: String, _ ok: () async -> Bool) async throws {
        let end = Date() + 8; while !(await ok()) { guard Date() < end else { XCTFail("never came: \(what)"); throw CancellationError() }; try await Task.sleep(for: .milliseconds(3)) }
    }
    /// Everything there is to try; nothing may open, go out or change a name.
    private func nothingGoes(_ s: PedalStore, _ bridge: AgentBridge, _ pedal: FakePedal, _ what: String, says: String) async {
        let from = await pedal.writes.count
        XCTAssertFalse(s.openSaveAs(), what); XCTAssertFalse(s.openSaveAs(into: 5), what); XCTAssertFalse(s.openDelete(1), what); XCTAssertFalse(s.openRename(), what)
        XCTAssertTrue(s.notice?.contains(says) == true, "\(what): \(s.notice ?? "no notice")")
        s.requestAssignment(.ia, index: 3)
        let saveAs = await s.saveAs(index: 1, name: "Over something"), delete = await s.deletePreset(index: 1), rename = await s.rename("Another name")
        for why in [saveAs, delete, rename] { XCTAssertTrue(why?.contains(says) == true, "\(what): \(why ?? "done")") }
        let saved = await s.save().ok, moved = await s.movePreset(from: 3, to: 7), assigned = await s.assignFootswitch(.ia, index: 3)
        s.notice = nil; _ = await s.movePreset(from: 3, to: 7); XCTAssertTrue(s.notice?.contains(says) == true, "\(what), move: \(s.notice ?? "no notice")")
        XCTAssertFalse(saved, what); XCTAssertFalse(moved, what); XCTAssertFalse(assigned, what)
        XCTAssertFalse(s.saveAsOpen, what); XCTAssertNil(s.deleteTarget, what); XCTAssertFalse(s.renameRequested, what); XCTAssertNil(s.pendingAssignment, what)
        let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }
        XCTAssertTrue(Self.byTheList.isDisjoint(with: sent), "\(what): \(sent)")
    }
    private func assistantGetsNothing(_ bridge: AgentBridge, _ what: String) async {
        for (tool, args) in [("save_as", ["name": "From outside"]), ("rename", ["name": "From outside"]), ("assign_footswitch", ["footswitch": "IA", "preset": 4]), ("save", [:]), ("list_presets", [:])] as [(String, JSONValue)] {
            let why = refusal(await bridge.call(tool, args: args, client: "test")); XCTAssertFalse(why.isEmpty, "\(what), \(tool)")
        }
    }

    /// Shift-Command-S and Return while the editor says "Syncing…".
    func testNothingGoesByTheListWhileItIsRead() async throws {
        let s = store(), b = try bridge(s), connecting = Task { await s.connect(demo: true, demoReplyMs: 700) }
        try await until("the demo pedal") { s.connected && s.rawSession != nil }
        let pedal = try XCTUnwrap(s.demoPedal), before = await pedal.state
        await nothingGoes(s, b, pedal, "syncing", says: "still reading the presets")
        await connecting.value
        XCTAssertNotNil(s.firstRead.number); XCTAssertNil(s.presetListRefusal); XCTAssertTrue(s.openSaveAs()); s.saveAsOpen = false
        let after = await pedal.state; XCTAssertEqual(after.presetNames, before.presetNames); await s.disconnect()
    }
    /// The answer is not complete: the reason and a way to try again, not "Syncing…" for ever.
    func testAFirstReadThatFailedCanBeRepeated() async throws {
        let s = store(), b = try bridge(s); s.prepareDemoPedal = { p in await p.mutate { $0.presetNames.removeLast() } }
        await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        guard case .failed = s.firstRead else { return XCTFail("\(s.firstRead)") }
        XCTAssertTrue(s.error?.contains("not complete") == true, s.error ?? ""); XCTAssertNil(s.metadata); XCTAssertNil(s.state)
        await nothingGoes(s, b, pedal, "failed", says: "Press Refresh")
        s.refresh(); try await until("the second failure") { if case .failed = s.firstRead { s.log.filter { $0.contains("Sync failed") }.count == 2 } else { false } }
        await pedal.mutate { $0.presetNames.append("") }
        s.readFirstAgain(); s.readFirstAgain(); try await until("the lists") { s.firstRead.number != nil }
        XCTAssertNil(s.error); XCTAssertEqual(s.presetNames.count, 64); XCTAssertNil(s.presetListRefusal); XCTAssertEqual(s.log.filter { $0.contains("Synced:") }.count, 1); await s.disconnect()
    }
    /// The screen still shows the last connection's names while the pedal comes back, and after that went wrong.
    func testTheNamesOfTheLastConnectionDontCount() async throws {
        let s = store(), b = try bridge(s); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        XCTAssertTrue(s.openSaveAs(into: 30)); s.openDelete(3); let first = s.firstRead.number; XCTAssertNil(s.presetListRefusal(since: first))
        await s.sessionLost(); XCTAssertNil(s.firstRead.number); XCTAssertFalse(s.saveAsOpen); XCTAssertNil(s.deleteTarget); XCTAssertNotNil(s.metadata, "still shown")
        await pedal.mutate { $0.presetNames.removeLast() }; await s.startSession()
        XCTAssertNil(s.metadata); XCTAssertNil(s.state, "the connect card, with Try again"); XCTAssertNil(s.footswitch)
        await nothingGoes(s, b, pedal, "reconnected, not read", says: "Press Refresh"); await assistantGetsNothing(b, "reconnected, not read")
        await pedal.mutate { $0.presetNames.append("") }; s.refresh(); try await until("the lists") { s.presetListRefusal == nil }
        XCTAssertTrue(s.presetListRefusal(since: first)?.contains("connected again") == true)
        let why = await s.saveAs(index: 30, name: "Now it may"); XCTAssertNil(why); try await until("the switch") { s.presetIndex == 30 && !s.loads.loading }; await s.disconnect()
    }
    /// The connection is lost and made again between the click and the save: while a preview is being stopped.
    func testAnotherConnectionInTheMiddleStopsIt() async throws {
        for what in ["save", "save as", "delete", "rename", "assign", "move"] {
            let s = store(); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
            let ir = try await XCTUnwrapAsync(await s.ensureLibrary()).factoryIRs[0]; let playing = await s.startIRPreview(IRRef(factory: true, index: ir.index, name: ir.name)); XCTAssertTrue(playing)
            var h = FakePedal.Hooks(); h.writeDelayMs = 150; await pedal.setHooks(h); let from = await pedal.writes.count
            let acting = Task { () -> Bool in
                switch what {
                case "save": return await s.save().ok
                case "save as": return await s.saveAs(index: 30, name: "Too late") == nil
                case "delete": return await s.deletePreset(index: 3) == nil
                case "rename": return await s.rename("Too late") == nil
                case "assign": return await s.assignFootswitch(.ia, index: 3)
                default: return await s.movePreset(from: 3, to: 7)
                }
            }
            try await Task.sleep(for: .milliseconds(60)); await s.sessionLost(); await pedal.setHooks(.init()); await s.startSession()
            let done = await acting.value; XCTAssertFalse(done, what)
            let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }; XCTAssertTrue(Self.byTheList.isDisjoint(with: sent), "\(what): \(sent)"); await s.disconnect()
        }
    }
    /// Another pedal answers after the link was lost: other names, another preset, other footswitches. Nothing of the first one is
    /// told or written any more, from the moment the link is gone.
    func testNothingOfTheLastPedalIsUsedForTheNext() async throws {
        let s = store(), b = try bridge(s); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        _ = await s.ensureLibrary(); s.slotChooser = .init(kind: .cab, name: "x", factory: true, index: 0); let old = s.presetNames
        await s.sessionLost(); XCTAssertNil(s.library); XCTAssertNil(s.slotChooser)
        await pedal.mutate { $0.presetNames = (0..<64).map { "Other \($0 + 1)" }; $0.presetIndex = 20; $0.footswitch[.ia] = 33 }
        await pedal.setReplyDelay(250); let back = Task { await s.startSession() }; try await until("the new session") { s.rawSession != nil }
        let saved = await s.save().ok; XCTAssertFalse(saved)
        async let presets = b.call("list_presets", args: .object([:]), client: "test"), status = b.call("get_status", args: .object([:]), client: "test"), current = b.call("get_current_preset", args: .object([:]), client: "test")
        for (what, o) in [("list_presets", await presets), ("get_status", await status), ("get_current_preset", await current)] {
            guard case .success(let v) = o else { continue }   // a refusal tells nothing
            let text = String(decoding: try JSONEncoder().encode(v), as: UTF8.self); for name in old where name.count > 4 { XCTAssertFalse(text.contains("\"\(name)\""), "\(what) tells \(name)") }
        }
        await back.value; XCTAssertEqual(s.presetIndex, 20); XCTAssertEqual(s.footswitch?[.ia], 33); await pedal.setReplyDelay(2)
        let again = await s.save().ok; XCTAssertTrue(again); let names = await pedal.writes.filter { Frame.type(of: $0) == 3 }.compactMap { Frame.body(of: $0).flatMap { ProtoFields.parse($0).string(5) } }
        XCTAssertEqual(names, ["Other 21"]); await s.disconnect()
    }
    /// A footswitch is pressed while the preview is being stopped: the other preset is still loading when the stop is confirmed
    /// (`slow` the writes), or has been read by then (`slow` the stop's answer).
    func testAFootswitchDuringTheStopEndsIt() async throws {
        for what in ["save", "save as", "delete", "rename", "assign"] { for slowWrites in [true, false] {   // (a move goes by the list alone, whatever plays)
            let s = store(), how = "\(what), slow writes \(slowWrites)"; await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
            let ir = try await XCTUnwrapAsync(await s.ensureLibrary()).factoryIRs[0]; let playing = await s.startIRPreview(IRRef(factory: true, index: ir.index, name: ir.name)); XCTAssertTrue(playing)
            while await s.session!.isBusy { try await Task.sleep(for: .milliseconds(3)) }
            var h = FakePedal.Hooks(); if slowWrites { h.writeDelayMs = 120; await pedal.setHooks(h) } else { await pedal.setReplyDelay(500) }
            let from = await pedal.writes.count
            let acting = Task { () -> Bool in
                switch what {
                case "save": return await s.save().ok
                case "save as": return await s.saveAs(index: 30, name: "Too late") == nil
                case "delete": return await s.deletePreset(index: 3) == nil
                case "rename": return await s.rename("Too late") == nil
                default: return await s.assignFootswitch(.ia, index: 3)
                }
            }
            if slowWrites { try await Task.sleep(for: .milliseconds(40)) } else { try await until("the stop") { await pedal.writes.dropFirst(from).contains { Frame.type(of: $0) == 148 } }; await pedal.setReplyDelay(2) }
            await pedal.mutate { $0.presetIndex = 9; $0.dirty = false }; await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 9).build())
            let done = await acting.value; XCTAssertFalse(done, how)
            let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }; XCTAssertTrue(Self.byTheList.isDisjoint(with: sent.filter { $0 != 29 }), "\(how): \(sent)")
            await s.disconnect()
        } }
    }
    /// Questions that only read, and the receipt for a preset change on the pedal (30); nothing else may go out before the first
    /// read is complete.
    private static let questions: Set<UInt32> = [1, 30, 60, 95, 137]
    /// A short loss of the link: the screen keeps the last sound, clean, and an edit is made on the pedal meanwhile.
    private func comesBackEdited(_ what: String, _ during: (PedalStore, FakePedal) async throws -> Void) async throws {
        let s = store(); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        _ = await s.ensureLibrary(); while await s.session!.isBusy { try await Task.sleep(for: .milliseconds(3)) }
        await s.sessionLost(); XCTAssertNotNil(s.state, "still shown"); XCTAssertFalse(s.dirty)
        await pedal.mutate { $0.presetIndex = 20; $0.gateReduction = 77; $0.dirty = true }
        await pedal.setReplyDelay(600); let from = await pedal.writes.count, back = Task { await s.startSession() }
        try await until("the question") { await pedal.writes.count > from }
        try await during(s, pedal)
        let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }; XCTAssertTrue(Self.questions.isSuperset(of: sent), "\(what) sent \(sent)")
        XCTAssertNil(s.session, what); await back.value; await pedal.setReplyDelay(2)
        while await s.session!.isBusy { try await Task.sleep(for: .milliseconds(3)) }
        let after = await pedal.state; XCTAssertEqual(after.presetIndex, 20, what); XCTAssertEqual(after.gateReduction, 77, what); XCTAssertTrue(after.dirty, what)
        XCTAssertEqual(s.presetIndex, 20, what); XCTAssertTrue(s.dirty, what)
        // Now the usual question comes, and nothing goes out before its answer.
        let quiet = await pedal.writes.count; s.selectPreset(4); XCTAssertEqual(s.pendingPreset, 4, what); XCTAssertNil(s.renameAfterLoad, what)
        try await Task.sleep(for: .milliseconds(30)); let more = await pedal.writes.dropFirst(quiet).compactMap { Frame.type(of: $0) }; XCTAssertFalse(more.contains(29), what); await s.disconnect()
    }
    func testChoosingAPresetWaitsForTheFirstRead() async throws {
        let ways: [(String, @MainActor (PedalStore) -> Void)] = [("a row", { $0.selectPreset(4) }), ("Rename on another row", { $0.requestRename(4) }), ("Next", { $0.stepPreset(1) }), ("Previous", { $0.stepPreset(-1) }),
            ("a footswitch", { $0.selectPreset($0.footswitch![.iia]) }), ("the answer to a question", { $0.switchPreset(4) }), ("Save and switch", { $0.saveAndSwitch(4) })]
        for (what, choose) in ways {
            try await comesBackEdited(what) { s, _ in choose(s); try await Task.sleep(for: .milliseconds(60)); XCTAssertTrue(s.notice?.contains("still reading") == true, "\(what): \(s.notice ?? "silent")"); XCTAssertNil(s.pendingPreset, what) }
        }
    }
    /// Everything that writes to the pedal, at once, on a screen that still shows the last sound.
    func testTheEditorIsReadOnlyUntilTheFirstRead() async throws {
        try await comesBackEdited("everything") { s, _ in
            let shown = (s.amp, s.captureVolumeDb, s.gateOn, s.captureSlot, s.cab.slot, s.cab.levelDb, s.blocks[.pre1]?.on, s.presetTempo)
            s.setAmp(.gain, 3, commit: true); s.setCaptureVolume(-9, commit: true); s.setCapture(slot: 7); s.toggleCapture()
            s.setGate(on: !s.gateOn); s.setGateReduction(3, commit: true); s.setFX(.pre1, on: false); s.setFXModel(.pre2, Models.list(for: "pre2")[0]); s.setFXParam(.pre1, index: 0, value: 1, commit: true)
            s.selectCab(slot: 4); s.setCabLevel(-9, commit: true); s.setCabHighPass(300, commit: true); s.setCabLowPass(3000, commit: true); let mic = await s.changeCabMic("Ribbon 121", position: 2); XCTAssertFalse(mic)
            s.setTempo(99, live: false); s.setTempo(98, live: true); s.nudgeTempo(97); s.dragTempo(96); s.endTempoDrag(); s.tapTempo(); s.tapTempo()
            s.setExpression(ExpressionAssignments()); s.clearExpression(); s.setMute(.outputs, true); s.setMute(.input, true); s.tuner(on: true); s.setDeviceSettings(brightness: 3, usbVolumeDb: -19)
            let saved = await s.save().ok, discarded = await s.discardEdits(), scanned = await s.scanSlotUsage(); XCTAssertFalse(saved); XCTAssertFalse(discarded); XCTAssertFalse(scanned)
            for why in [await s.saveAs(index: 30, name: "Too early"), await s.deletePreset(index: 3), await s.rename("Too early")] { XCTAssertNotNil(why) }
            s.requestAssignment(.ia, index: 3); let assigned = await s.assignFootswitch(.ia, index: 3), moved = await s.movePreset(from: 3, to: 7); XCTAssertFalse(assigned); XCTAssertFalse(moved)
            let capture = Library.parse(StateEncoder.library(.demo())).factoryCaptures[0]
            let loaded = await s.loadLibraryCapture(capture, factory: true, into: 3), cab = await s.loadLibraryCab(Library.parse(StateEncoder.library(.demo())).factoryIRs[0], factory: true, into: 3); XCTAssertFalse(loaded); XCTAssertFalse(cab)
            let ir = IRRef(factory: false, index: 0, name: "x"), plays = await s.startIRPreview(ir); XCTAssertFalse(plays); s.requestIRDelete(ir); await s.deleteLibraryIR(ir); XCTAssertNil(s.auditions.irDelete)
            let live = await s.startCapturePreview(fetch: { XCTFail("fetched"); throw CancellationError() }); XCTAssertNotNil(live)
            do { _ = try await s.uploadCapture(cns: [1], record: CaptureRecord(hash: "", name: "x", cloudUUID: "", authorId: "", authorName: "", description: "", deviceType: "", tags: [], gainType: 0, instrumentType: "")) { _, _ in }; XCTFail("sent") } catch {}
            let mode = s.tempoIsGlobal, metronome = s.pedalMetronome.muted; s.setTempoMode(global: !mode); s.togglePedalMetronome(); s.setPedalTabShown(true); XCTAssertEqual(s.tempoIsGlobal, mode); XCTAssertEqual(s.pedalMetronome.muted, metronome)
            let cloudIR = await s.receiveCloudIR(CloudIRBundle(wav: [1], productId: "x", name: "x", filename: "x.wav")); XCTAssertFalse(cloudIR.ok); XCTAssertTrue(cloudIR.error.contains("still reading"), cloudIR.error)
            s.showCaptureInfo(slot: 3, anchor: .slot(3)); try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(s.amp, shown.0); XCTAssertEqual(s.captureVolumeDb, shown.1); XCTAssertEqual(s.gateOn, shown.2); XCTAssertEqual(s.captureSlot, shown.3); XCTAssertEqual(s.cab.slot, shown.4); XCTAssertEqual(s.cab.levelDb, shown.5)
            XCTAssertEqual(s.blocks[.pre1]?.on, shown.6); XCTAssertEqual(s.presetTempo, shown.7, "nothing shows that did not happen")
            XCTAssertFalse(s.tunerOn); XCTAssertNil(s.deviceSettings, "the last pedal's"); XCTAssertNil(s.expression)
        }
    }
    /// A link lost while the other preset loads forgets the rename; so does another preset than the one asked for.
    func testAPendingRenameEndsWithTheLink() async throws {
        let s = store(); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        await pedal.setReplyDelay(300); s.requestRename(6); XCTAssertEqual(s.renameAfterLoad, 6); await s.sessionLost(); XCTAssertNil(s.renameAfterLoad)
        await pedal.setReplyDelay(2); await s.startSession(); s.presetShown(6); XCTAssertFalse(s.renameRequested)
        s.requestRename(8); try await until("preset 9") { s.presetIndex == 8 && !s.loads.loading }; s.presetShown(8); XCTAssertTrue(s.renameRequested); s.renameRequested = false
        s.requestRename(9); s.presetShown(10); XCTAssertNil(s.renameAfterLoad); XCTAssertFalse(s.renameRequested); await s.disconnect()
    }
    /// The answer with the lists is lost, and a footswitch brings a fresh state: that is no first read. No tool tells anything of
    /// the last connection, and none changes anything.
    func testNoToolAnswersBeforeTheFirstRead() async throws {
        let s = store(), b = try bridge(s); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        let old = s.presetNames.filter { $0.count > 4 } + (s.metadata?.captureNames ?? []).filter { $0.count > 4 }
        _ = await b.call("list_library", args: ["kind": "capture"], client: "test"); await s.sessionLost()
        await pedal.mutate { p in p.presetNames = (0..<64).map { "Other \($0 + 1)" }; p.captureNames = p.captureNames.indices.map { "New capture \($0)" } }
        await pedal.setListAnswer { _ in nil }; let from = await pedal.writes.count, back = Task { await s.startSession() }; try await until("the question") { await pedal.writes.count > from }
        await pedal.mutate { $0.presetIndex = 5 }; await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, 5).build()); try await until("the fresh state") { s.presetIndex == 5 && !s.loads.loading }
        let args: [String: JSONValue] = ["apply_tone": ["amp": ["gain": 5]], "set_amp": ["gain": 5], "set_effect": ["slot": "pre1", "on": false], "set_effect_param": ["slot": "pre1", "param": "Drive", "value": 1], "set_gate": ["on": false],
            "set_cab_tone": ["high_pass_hz": 200], "use_capture_slot": ["slot": 3], "use_cab_slot": ["slot": 3], "set_tempo": ["bpm": 99], "select_preset": ["number": 9], "preview_cab": ["name": "x", "source": "factory"], "save_as": ["name": "From outside"], "rename": ["name": "From outside"],
            "load_capture_into_slot": ["name": "x", "slot": 3, "source": "factory"], "load_cab_into_slot": ["name": "x", "slot": 3, "source": "factory"], "set_cab_mic": ["mic": "Ribbon 121", "position": 2], "assign_footswitch": ["footswitch": "IA", "preset": 4], "list_library": ["kind": "capture"],
            "cloud_preview": ["product_id": "5d3e0c10-0d00-4a11-8c55-0000000000a5"], "cloud_send": ["product_id": "5d3e0c10-0d00-4a11-8c55-0000000000a5"],
            "import_preset": ["library_id": "p_0123abcd"], "save_preset_to_library": ["from_current": true]]
        let offlineExceptStatus = MCPRules.offlineTools.subtracting(["get_status"])
        let tools = try XCTUnwrap(b.contract).tools.map(\.name).filter { !offlineExceptStatus.contains($0) }; XCTAssertGreaterThan(tools.count, 25)
        let calls = tools.map { tool in (tool, Task { await b.call(tool, args: args[tool] ?? [:], client: "test") }) }
        for (tool, call) in calls {
            switch await call.value {
            case .success(let v):
                XCTAssertEqual(tool, "get_status", "answered"); let text = String(decoding: try JSONEncoder().encode(v), as: UTF8.self)
                for name in old { XCTAssertFalse(text.contains("\"\(name)\""), "\(tool) tells \(name)") }
            case .failure(let r): XCTAssertTrue(r.message.contains("still reading"), "\(tool): \(r.message)")
            }
        }
        XCTAssertFalse(s.saveAsOpen); XCTAssertNil(s.agentPrompt); let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }; XCTAssertTrue(Self.questions.isSuperset(of: sent), "\(sent)")
        await pedal.setListAnswer(nil); await back.value; s.refresh(); try await until("the lists") { s.firstRead.number != nil }
        guard case .success(let now) = await b.call("get_current_preset", args: [:], client: "test") else { return XCTFail("no answer") }; XCTAssertEqual(now["name"], "Other 6"); await s.disconnect()
    }
    /// The read answer waits for something, and the link goes and comes back meanwhile.
    func testAnAnswerBegunOnTheLastConnectionIsNotGiven() async throws {
        let s = store(), b = try bridge(s); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal)
        await pedal.setReplyDelay(400); let from = await pedal.writes.count, asking = Task { await b.call("list_library", args: ["kind": "capture"], client: "test") }
        try await until("the question") { await pedal.writes.dropFirst(from).contains { Frame.type(of: $0) == 76 } }
        await s.sessionLost(); await pedal.mutate { p in p.captureNames = p.captureNames.map { "New " + $0 } }; await pedal.setReplyDelay(2); await s.startSession()
        guard case .failure = await asking.value else { return XCTFail("answered") }; await s.disconnect()
    }
    /// "Unsaved" from the last connection opens no question about a preset that has not been read.
    func testTheOldMarkAsksNothingBeforeTheFirstRead() async throws {
        let s = store(); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal); while await s.session!.isBusy { try await Task.sleep(for: .milliseconds(3)) }
        s.dirty = true; await s.sessionLost(); await pedal.setReplyDelay(300); let from = await pedal.writes.count, back = Task { await s.startSession() }
        try await until("the question") { await pedal.writes.count > from }
        s.selectPreset(4); XCTAssertNil(s.pendingPreset); XCTAssertTrue(s.notice?.contains("still reading") == true, s.notice ?? "silent"); await back.value; XCTAssertNil(s.pendingPreset); await s.disconnect()
    }
    /// A footswitch brings a fresh state, the lists are still missing: an edit neither shows nor goes out. Once the first read has
    /// failed, a state alone doesn't put the sound back on screen: the card with "Try again" stays.
    func testAStateAloneIsNoFirstRead() async throws {
        let s = store(); await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal); while await s.session!.isBusy { try await Task.sleep(for: .milliseconds(3)) }
        func press(_ i: Int) async { await pedal.mutate { $0.presetIndex = i }; await pedal.notifyAsPedal(type: 29, body: ProtoWriter().int(1, 1).int(4, UInt64(i)).build()) }
        await s.sessionLost(); await pedal.setListAnswer { _ in nil }; let from = await pedal.writes.count, back = Task { await s.startSession() }; try await until("the question") { await pedal.writes.count > from }
        await press(5); try await until("the fresh state") { s.presetIndex == 5 && !s.loads.loading }
        let gain = s.amp[.gain]; s.notice = nil; s.setAmp(.gain, 3, commit: true); XCTAssertEqual(s.amp[.gain], gain, "nothing shows that did not happen"); XCTAssertTrue(s.notice?.contains("still reading") == true, s.notice ?? "silent")
        await back.value; guard case .failed = s.firstRead else { return XCTFail("\(s.firstRead)") }; XCTAssertNil(s.state)
        let asked = await pedal.writes.filter { $0 == Writes.stateRequest }.count; await press(7); try await until("the state") { await pedal.writes.filter { $0 == Writes.stateRequest }.count > asked }
        try await Task.sleep(for: .milliseconds(150)); XCTAssertNil(s.state, "the card stays")
        let sent = await pedal.writes.dropFirst(from).compactMap { Frame.type(of: $0) }; XCTAssertTrue(Self.questions.isSuperset(of: sent), "\(sent)"); await s.disconnect()
    }
    /// All the lists and no state: zeros would pass for preset 1.
    func testListsWithoutAStateAreNoFirstRead() async throws {
        let s = store(); s.prepareDemoPedal = { p in await p.mutate { $0.presetIndex = 20 }
            await p.setListAnswer { body in let f = ProtoFields.parse(body); var w = ProtoWriter(); for n in [17, 18, 19] { for x in f[n] { w = w.bytes(n, x.bytes ?? []) } }; return w.build() } }
        await s.connect(demo: true, demoReplyMs: 2); let pedal = try XCTUnwrap(s.demoPedal); guard case .failed = s.firstRead else { return XCTFail("\(s.firstRead)") }
        let saved = await s.save().ok, from = await pedal.writes.filter { Frame.type(of: $0) == 3 }.count; XCTAssertFalse(saved); XCTAssertEqual(from, 0)
        await pedal.setListAnswer(nil); s.readFirstAgain(); try await until("the first read") { s.firstRead.number != nil }; XCTAssertEqual(s.presetIndex, 20); await s.disconnect()
    }
    func testAnAssistantsDialogOpensOnlyWithTheList() async throws {
        let rig = try await StoreRig(), saving = Task { await rig.call("save_as", ["name": "From outside", "number": 40]) }
        try await rig.until("the sheet") { rig.store.saveAsOpen }; XCTAssertEqual(rig.store.saveAsTarget, 39)
        let why = await rig.store.saveAs(index: 39, name: "From outside"); XCTAssertNil(why); let answer = refusal(await saving.value); XCTAssertEqual(answer, ""); await rig.close()
    }
    private func XCTUnwrapAsync<V>(_ v: V?) async throws -> V { try XCTUnwrap(v) }
}
