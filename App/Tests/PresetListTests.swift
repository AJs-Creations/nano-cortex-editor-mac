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
        let saved = await s.save(), moved = await s.movePreset(from: 3, to: 7), assigned = await s.assignFootswitch(.ia, index: 3)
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
        try await until("the demo pedal") { s.connected && s.session != nil }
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
                case "save": return await s.save()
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
    func testAnAssistantsDialogOpensOnlyWithTheList() async throws {
        let rig = try await StoreRig(), saving = Task { await rig.call("save_as", ["name": "From outside", "number": 40]) }
        try await rig.until("the sheet") { rig.store.saveAsOpen }; XCTAssertEqual(rig.store.saveAsTarget, 39)
        let why = await rig.store.saveAs(index: 39, name: "From outside"); XCTAssertNil(why); let answer = refusal(await saving.value); XCTAssertEqual(answer, ""); await rig.close()
    }
    private func XCTUnwrapAsync<V>(_ v: V?) async throws -> V { try XCTUnwrap(v) }
}
