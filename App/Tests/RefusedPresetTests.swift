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

    // MARK: unsaved edits on the preset that stayed loaded (only the state read after the refusal says so, no report does)

    /// The change to `preset` is refused once, after `skip` that were not; right before, the gain is turned to 99 on the pedal.
    /// A second try would be let through, and the edit would be gone. `unreadable`: nor is a state answered from then on.
    private func refuseOnce(_ preset: Int, after skip: Int = 0, unreadable: Bool = false, _ rig: StoreRig) async {
        let pedal = rig.pedal, count = Count()
        await pedal.setWriteGate { bytes in
            guard Frame.type(of: bytes) == 29, let body = Frame.body(of: bytes), Int(ProtoFields.parse(body).int(4) ?? 0) == preset else { return }
            var h = FakePedal.Hooks()
            if count.next() == skip {
                h.refusePresetLoads = [preset]; h.dropStateReads = unreadable
                await pedal.mutate { $0.amp[.gain] = 99; $0.dirty = true }
            }
            await pedal.setHooks(h)
        }
    }
    private func loads(_ rig: StoreRig, since from: Int) async -> [Int] {
        await rig.pedal.writes.dropFirst(from).filter { Frame.type(of: $0) == 29 }.compactMap { Frame.body(of: $0) }.map { Int(ProtoFields.parse($0).int(4) ?? 0) }
    }
    private func checkEditIsThere(_ rig: StoreRig, muted: Bool = true, file: StaticString = #filePath, line: UInt = #line) async throws {
        let s = await rig.pedal.state
        XCTAssertEqual(s.amp[.gain], 99, "the edit is still on the pedal", file: file, line: line); XCTAssertTrue(s.dirty, file: file, line: line)
        XCTAssertEqual(s.muteOutputs, muted, "the output stays muted", file: file, line: line)
        await rig.pedal.setHooks(FakePedal.Hooks())
        try await rig.until("unsaved in the editor", file: file, line: line) { rig.store.dirtyForPrompt }
    }

    func testABackupStopsAtARefusalOverUnsavedEdits() async throws {
        for unreadable in [false, true] {
            try await StoreRig.with { rig in
                try await self.prepare(rig, origin: 0); await self.refuseOnce(7, unreadable: unreadable, rig)
                let from = await rig.sent(), r = await rig.store.runMutedBackup()
                let sent = await self.loads(rig, since: from); XCTAssertEqual(sent, [7], "no second try, no other preset, no way back")
                XCTAssertFalse(r.ok); XCTAssertFalse(r.muteRestored); XCTAssertTrue(r.errors.contains { $0.message.contains("refused") && $0.message.contains("unsaved edits") }, "\(r.errors)")
                try await self.checkEditIsThere(rig)
            }
        }
    }

    func testABackupOnItsWayBackStopsAtARefusalOverUnsavedEdits() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 0); await self.refuseOnce(0, rig)
            let from = await rig.sent(), r = await rig.store.runMutedBackup()
            let sent = await self.loads(rig, since: from); XCTAssertEqual(sent, [7, 15, 0])
            XCTAssertFalse(r.originRestored); XCTAssertFalse(r.muteRestored); XCTAssertTrue(r.originRestoreWarning?.contains("unsaved edits") == true, r.originRestoreWarning ?? "none")
            try await self.checkEditIsThere(rig)
        }
    }

    /// The load before writing, the reload after the save, and the way back to preset 1.
    func testARestoreStopsAtARefusalOverUnsavedEdits() async throws {
        for (preset, skip, unreadable, expected) in [(15, 0, false, [15]), (15, 0, true, [15]), (15, 1, false, [15, 15]), (0, 0, false, [15, 15, 0])] {
            try await StoreRig.with { rig in
                try await self.prepare(rig, origin: 0)
                let made = await rig.store.runMutedBackup(), valid = try rig.store.loadAndValidateBackupForRestore(backupId: try XCTUnwrap(made.backupId)).get()
                try await rig.settled(); await self.refuseOnce(preset, after: skip, unreadable: unreadable, rig)
                let from = await rig.sent(), r = await rig.store.runMutedRestore(validatedBackup: valid, options: self.options([16]))
                let sent = await self.loads(rig, since: from); XCTAssertEqual(sent, expected, "preset \(preset + 1), \(skip) before")
                XCTAssertFalse(r.originVerified); XCTAssertFalse(r.muteRestored)
                if preset == 15 { XCTAssertEqual(r.pauseState, unreadable ? "state_unconfirmed" : "dirty"); XCTAssertTrue(r.pauseReason?.contains("refused") == true, r.pauseReason ?? "none") }
                else { XCTAssertTrue(r.originWarning?.contains("unsaved edits") == true, r.originWarning ?? "none") }
                try await self.checkEditIsThere(rig)
            }
        }
    }

    /// The slot scan mutes nothing, but it doesn't go back to preset 1 over them either.
    func testASlotScanStopsAtARefusalOverUnsavedEdits() async throws {
        for unreadable in [false, true] {
            try await StoreRig.with { rig in
                try await self.prepare(rig, origin: 0); await self.refuseOnce(7, unreadable: unreadable, rig)
                let from = await rig.sent(), complete = await rig.store.scanSlotUsage(); XCTAssertFalse(complete)
                let sent = await self.loads(rig, since: from); XCTAssertEqual(sent, [0, 7], "no way back, state unreadable: \(unreadable)")
                try await self.checkEditIsThere(rig, muted: false)
            }
        }
    }

    /// Without unsaved edits a refusal is tried once more, as before.
    func testARefusalWithNothingToLoseIsTriedAgain() async throws {
        try await StoreRig.with { rig in
            try await self.prepare(rig, origin: 0); await self.refuse([7], rig)
            let from = await rig.sent(); _ = await rig.store.runMutedBackup()
            let sent = await self.loads(rig, since: from); XCTAssertEqual(sent, [7, 7, 15, 0])
        }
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

private final class Count: @unchecked Sendable {
    private let lock = NSLock(); private var n = -1
    func next() -> Int { lock.withLock { n += 1; return n } }
}
