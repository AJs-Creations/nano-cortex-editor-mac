// Which presets use a slot is known after a scan that ran to its end on this connection, and not otherwise (DECISIONS #57):
// a slot that presets use must never be offered as unused.
import XCTest
import NanoCore

@MainActor
final class SlotScanTests: XCTestCase {
    /// What the editor and an assistant say about it; the question before a slot is overwritten is cancelled.
    private func notKnown(_ rig: StoreRig, _ what: String) async throws {
        XCTAssertNil(rig.store.usage, what); XCTAssertNil(rig.store.scanning, what)
        guard case .success(let u) = await rig.call("get_slot_usage") else { return XCTFail("\(what): no answer") }
        XCTAssertEqual(u["scanned"], false, what); XCTAssertEqual(u["capture"], .null, what); XCTAssertEqual(u["cab"], .null, what)
        let said = try await question(rig); XCTAssertTrue(said.contains("is not known"), "\(what): \(said)"); XCTAssertFalse(said.contains("No preset uses it"), "\(what): \(said)")
    }
    private func question(_ rig: StoreRig) async throws -> String {
        let read = await rig.store.ensureLibrary(), name = try XCTUnwrap(read?.factoryCaptures.first?.name)
        let asking = Task { await rig.call("load_capture_into_slot", ["source": "factory", "name": .string(name), "slot": 1]) }
        try await rig.until("the question") { rig.store.agentPrompt != nil }
        let said = rig.store.agentPrompt?.lines.joined(separator: " ") ?? ""; rig.store.answerAgentPrompt(false); _ = await asking.value; return said
    }
    private func scanned(_ rig: StoreRig) async throws {
        let done = await rig.store.scanSlotUsage(); XCTAssertTrue(done); XCTAssertNotNil(rig.store.usage); try await rig.settled()
        guard case .success(let u) = await rig.call("get_slot_usage") else { return XCTFail("no answer") }; XCTAssertEqual(u["scanned"], true)
        let said = try await question(rig); XCTAssertFalse(said.contains("is not known"), said)
    }

    /// The link goes before the first answer, and halfway. An earlier scan doesn't make up for it.
    func testAScanThatALostLinkEndsTellsNothing() async throws {
        for halfway in [false, true] {
            for before in [false, true] {
                let what = "\(halfway ? "halfway" : "before the first answer"), \(before ? "after a whole scan" : "the first scan")"
                let rig = try await StoreRig(), s = rig.store; if before { try await scanned(rig) }
                await rig.pedal.setReplyDelay(halfway ? 10 : 400); let from = await rig.pedal.writes.count, scan = Task { await s.scanSlotUsage() }
                try await rig.until("the scan") { halfway ? (s.scanning ?? 0) >= 6 : await rig.types(since: from).contains(29) }
                if !halfway { XCTAssertEqual(s.scanning, 0, what) }
                await s.sessionLost(); let done = await scan.value; XCTAssertFalse(done, what); XCTAssertNil(s.usage, what)
                await rig.pedal.setReplyDelay(5); await s.startSession(); XCTAssertNotNil(s.firstRead.number, what); try await rig.settled()
                try await notKnown(rig, what)
                try await scanned(rig); await rig.close()
            }
        }
    }
    /// The same when the pedal is back before the scan has noticed.
    func testAScanThatEndsAfterTheReconnectTellsNothing() async throws {
        let rig = try await StoreRig(), s = rig.store; await rig.pedal.setReplyDelay(10); let scan = Task { await s.scanSlotUsage() }
        try await rig.until("the scan") { (s.scanning ?? 0) >= 6 }
        let lost = Task { await s.sessionLost(); await s.startSession() }; _ = await scan.value; await lost.value; try await rig.settled()
        try await notKnown(rig, "reconnected"); await rig.close()
    }
    /// No answer, one that is no state, also with the right preset number, one about another preset: the scan stops, and the presets it missed may use any slot.
    func testAScanThatStopsTellsNothing() async throws {
        let other = StateEncoder.dump(.demo(), withLists: false), cases: [(String, @Sendable ([UInt8]) -> [UInt8]?)] = [
            ("no answer", { _ in nil }), ("no state", { _ in ProtoWriter().int(1, 1).build() }), ("only the number", { ProtoWriter().int(1, 1).int(13, ProtoFields.parse($0).int(13) ?? 0).build() }), ("another preset", { _ in other })]
        let all = cases.map { what, answer in Task {
            let rig = try await StoreRig(), s = rig.store; try await self.scanned(rig)
            await rig.pedal.setReplyDelay(10); let scan = Task { await s.scanSlotUsage() }; try await rig.until("the scan") { (s.scanning ?? 0) >= 6 }
            await rig.pedal.setStateAnswer(answer); let done = await scan.value; XCTAssertFalse(done, what); XCTAssertTrue(s.notice?.contains("not known") == true, "\(what): \(s.notice ?? "")")
            await rig.pedal.setStateAnswer(nil); await rig.pedal.setReplyDelay(5); try await rig.until("the preset") { !s.loads.loading }
            try await rig.settled(); try await self.notKnown(rig, what); await rig.close()
        } }
        for one in all { try await one.value }
    }
    private let bundle = CaptureBundle(cns: [UInt8](repeating: 7, count: 900), record: CaptureRecord(hash: String(repeating: "ab", count: 32), name: "Offered", cloudUUID: ""))
    /// A capture offered for sending was offered for the pedal that was connected; so was the slot for one that has been sent.
    func testAnOfferedCaptureGoesWithTheLink() async throws {
        let rig = try await StoreRig(), s = rig.store; s.offerSend(bundle); XCTAssertNotNil(s.pendingSend)
        await s.sessionLost(); XCTAssertNil(s.pendingSend); await s.startSession(); XCTAssertNil(s.pendingSend); try await rig.settled()
        await rig.pedal.setReplyDelay(300); let from = await rig.pedal.writes.count, sending = Task { await s.send(self.bundle) }
        try await rig.until("the library read after it") { await rig.types(since: from).contains(76) }
        await s.sessionLost(); await sending.value; XCTAssertNil(s.offerSlot)
        await rig.pedal.setReplyDelay(5); await s.startSession(); XCTAssertNil(s.offerSlot); XCTAssertNil(s.slotChooser); await rig.close()
    }
}
