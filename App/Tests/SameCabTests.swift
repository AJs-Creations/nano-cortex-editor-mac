// The same cab in two slots: what is read, shown and changed is the slot that plays, not the first one with that name.
import XCTest
import NanoCore

@MainActor
final class SameCabTests: XCTestCase {
    func testTheSlotThatPlaysIsTheOneRead() async throws {
        try await StoreRig.with { rig in
            let s = rig.store; await rig.pedal.mutate { $0.irNames[2] = $0.irNames[0] }; s.refresh()
            try await rig.until("the names") { s.metadata?.irNames[2] == s.metadata?.irNames[0] }; try await rig.settled()
            s.selectCab(slot: 1); try await rig.until("slot 1") { s.cab.slot == 1 && s.cab.loaded }; try await rig.settled(); let from = await rig.sent()
            await rig.pedal.mutate { $0.cabLevelDb = -7 }; s.selectCab(slot: 3); try await rig.until("the level") { s.cab.loaded && abs(s.cab.levelDb + 7) < 0.1 }; try await rig.settled()
            let asked = await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 95 }
            XCTAssertFalse(asked.isEmpty); XCTAssertTrue(asked.allSatisfy { $0 == Writes.cabRefresh(slot: 3) }); XCTAssertEqual(s.cab.slot, 3)
            let call = Task { await rig.call("set_cab_mic", ["position": 4]) }; try await rig.until("the question") { s.agentPrompt != nil }; s.resolveAgent(.prompt, .confirmed)
            guard case .success = await call.value else { return XCTFail("the mic change was refused") }; XCTAssertEqual(s.cab.slot, 3)
        }
    }
}
