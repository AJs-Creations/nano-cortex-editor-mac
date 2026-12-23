// Presets on footswitch IIA / IIB (8 and 16 here), and what the editor says when the pedal refuses a preset change.
import XCTest
import NanoCore

@MainActor
final class RefusedPresetTests: XCTestCase {
    /// Presets 1, 8 and 16 are used; 8 is on IIA, 16 on IIB; `origin` is loaded.
    private func prepare(_ rig: StoreRig, origin: Int) async throws {
        await rig.pedal.mutate { s in
            for i in 0..<64 { s.presetNames[i] = "" }
            s.presetNames[0] = "Clean One"; s.presetNames[7] = "Edge 80s"; s.presetNames[15] = "High Gain"
            s.footswitch = Footswitches(ia: 14, ib: 1, iia: 7, iib: 15)
            s.presetIndex = origin; s.muteOutputs = false; s.dirty = false
        }
        await rig.pedal.rememberPresets()
        _ = await rig.store.readTheList(); _ = await rig.store.refreshState(); await rig.store.readMonitoring()
        try await rig.settled(); await rig.pedal.clearLoadedPresets()
        rig.store.backup.timing = BackupTiming(muteTimeoutSeconds: 1.5, presetTimeoutSeconds: 1, listTimeoutSeconds: 5)
        rig.store.restore.settleMs = 5
        rig.store.restore.timing = RestoreTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 2, listTimeoutSeconds: 4)
    }
    private func refuse(_ presets: Set<Int>, _ rig: StoreRig) async { var h = FakePedal.Hooks(); h.refusePresetLoads = presets; await rig.pedal.setHooks(h) }

    func testABackupReadsAndReturnsToPresetsOnIIAAndIIB() async throws {
        for origin in [7, 15] {
            try await StoreRig.with { rig in
                try await self.prepare(rig, origin: origin)
                let r = await rig.store.runMutedBackup()
                XCTAssertTrue(r.ok, "\(r.errors)"); XCTAssertTrue(r.complete); XCTAssertEqual(r.counts, BackupCounts(ok: 3, empty: 61, partial: 0, failed: 0))
                XCTAssertTrue(r.originRestored); XCTAssertTrue(r.muteRestored); XCTAssertEqual(rig.store.presetIndex, origin)
                let state = await rig.pedal.state; XCTAssertEqual(state.presetIndex, origin); XCTAssertFalse(state.muteOutputs)
            }
        }
    }

    func testABackupSaysThatAPresetWasRefused() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 0); await self.refuse([7], rig)
            let r = await rig.store.runMutedBackup()
            XCTAssertEqual(r.counts.failed, 1); let why = r.errors.first { $0.preset == 8 }?.message ?? "none"
            XCTAssertTrue(why.contains("refused"), why); XCTAssertFalse(why.contains("respond in time"), why)
            XCTAssertTrue(rig.store.log.contains { $0.contains("refused") && $0.contains("preset 8") && $0.contains("preset 1") }, rig.store.log.suffix(30).joined(separator: "\n"))
            XCTAssertTrue(r.originRestored); XCTAssertTrue(r.muteRestored)
        }
    }

    /// The way back is refused: the output stays muted, and the warning says why.
    func testABackupThatMayNotReturnStaysMutedAndSaysWhy() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 7); await self.refuse([7], rig)
            let r = await rig.store.runMutedBackup()
            XCTAssertFalse(r.originRestored); XCTAssertFalse(r.muteRestored); XCTAssertTrue(r.originRestoreWarning?.contains("refused") == true, r.originRestoreWarning ?? "none")
            let muted = await rig.pedal.state.muteOutputs; XCTAssertTrue(muted)
        }
    }

    /// Restores a backup made on the same pedal, with preset 8 or 16 loaded, into both of them.
    func testARestoreWritesAndReturnsToPresetsOnIIAAndIIB() async throws {
        for origin in [7, 15] {
            try await StoreRig.with { rig in
                try await self.prepare(rig, origin: origin)
                let made = await rig.store.runMutedBackup(); let id = try XCTUnwrap(made.backupId); XCTAssertTrue(made.ok, "\(made.errors)")
                let valid = try rig.store.loadAndValidateBackupForRestore(backupId: id).get()
                let r = await rig.store.runMutedRestore(validatedBackup: valid, options: self.options([8, 16]))
                XCTAssertTrue(r.ok, "\(r.error ?? "") \(r.slotOutcomes)"); XCTAssertEqual(r.counts.verified + r.counts.verifiedWithWarnings, 2, "\(r.slotOutcomes)")
                XCTAssertTrue(r.originVerified); XCTAssertTrue(r.muteRestored)
                let state = await rig.pedal.state; XCTAssertEqual(state.presetIndex, origin); XCTAssertFalse(state.muteOutputs)
            }
        }
    }

    func testARestoreSaysThatAPresetWasRefused() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 0)
            let made = await rig.store.runMutedBackup(), valid = try rig.store.loadAndValidateBackupForRestore(backupId: try XCTUnwrap(made.backupId)).get()
            await self.refuse([15], rig)
            let from = await rig.sent(), r = await rig.store.runMutedRestore(validatedBackup: valid, options: self.options([16]))
            XCTAssertFalse(r.ok); let why = "\(r.slotOutcomes) \(r.error ?? "")"
            XCTAssertTrue(why.contains("refused"), why); XCTAssertFalse(why.contains("respond in time"), why)
            let sent = await rig.types(since: from); XCTAssertFalse(sent.contains(3), "nothing is saved"); XCTAssertFalse(sent.contains(26), "nor written to the preset that stayed loaded")
        }
    }
    private func options(_ slots: [Int]) -> RestoreOptions {
        RestoreOptions(mode: .selected, selectedSlots: slots, restoreSlots: false, restoreFootswitches: false, applyExpression: false, ensureEmptyCleared: false)
    }

    /// A click on a preset: the editor stays on the one the pedal has, says so, and can be used.
    func testARefusedClickIsToldAndChangesNothing() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 0); await self.refuse([7], rig)
            let s = rig.store; s.notice = nil; s.selectPreset(7)
            try await rig.until("the notice") { s.notice?.contains("refused") == true }
            try await rig.settled(); XCTAssertEqual(s.presetIndex, 0)
            await self.refuse([], rig); s.selectPreset(7); try await rig.until("preset 8") { s.presetIndex == 7 && !s.loads.loading }
        }
    }
}
