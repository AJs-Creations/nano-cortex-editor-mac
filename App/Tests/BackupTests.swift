// End-to-end Phase B muted 64-preset backup tests running the real PedalStore, Session,
// FakePedal (real BLE framing), and LibraryStore (persistent .index.lock + SHA-256 verification).

import Foundation
import XCTest
import NanoCore

@MainActor
final class BackupTests: XCTestCase {

    /// Configures a clean, fast 3-preset pedal (slots 1, 2, 3 used; 4..64 empty with hidden leftovers;
    /// slot 3 literally named "Empty"; pre2 bypassed FX; origin = slot 2).
    private func prepareSmallPedal(_ rig: StoreRig) async throws {
        await rig.pedal.mutate { s in
            for i in 0..<64 { s.presetNames[i] = "" }
            s.presetNames[0] = "Clean One"
            s.presetNames[1] = "Lead Two"
            s.presetNames[2] = "Empty"   // Non-empty slot literally named "Empty"!
            s.presetIndex = 1
            s.muteOutputs = false
            s.muteOutputsRawOverride = nil
            s.dirty = false
        }
        await rig.pedal.rememberPresets()
        // Plant hidden leftovers on empty slot 4 (index 3): must NEVER be loaded!
        await rig.pedal.mutate { s in
            s.presetEntries[2] = ProtoWriter()
                .string(1, "Empty")
                .message(4, ProtoWriter().string(1, "demo").string(2, "demo"))
                .build()
        }
        _ = await rig.store.readTheList()
        _ = await rig.store.refreshState()
        await rig.store.readMonitoring()
        try await rig.settled()
        await rig.pedal.clearLoadedPresets()
    }

    func testPreflightRefusalsOnPedalStore() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // 1. Dirty edits block backup
            s.setAmp(.gain, 200, commit: true)
            try await rig.until("dirty") { s.dirty }
            let pfDirty = s.requestBackupPedal()
            XCTAssertFalse(pfDirty.ok)
            XCTAssertEqual(pfDirty.code, .dirty)
            XCTAssertNotNil(s.backup.blockedMessage)
            XCTAssertFalse(s.backup.preflightOpen)
            _ = await s.discardEdits()
            try await rig.settled()

            // 2. Unreadable Mute Output blocks backup
            s.monitor.reportedOutputsRaw = nil
            let pfMute = s.requestBackupPedal()
            XCTAssertFalse(pfMute.ok)
            XCTAssertEqual(pfMute.code, .muteUnreadable)

            // Non-0/1 raw Mute Output also blocks pre-flight
            s.monitor.reportedOutputsRaw = 2
            let pfBadRaw = s.requestBackupPedal()
            XCTAssertFalse(pfBadRaw.ok)
            XCTAssertEqual(pfBadRaw.code, .muteUnreadable)

            await s.readMonitoring()
            try await rig.settled()

            // 3. Ready state opens mandatory pre-flight sheet (zero switches!)
            let from = await rig.sent()
            let pfOk = s.requestBackupPedal()
            XCTAssertTrue(pfOk.ok)
            XCTAssertTrue(s.backup.preflightOpen)
            XCTAssertEqual(pfOk.usedCount, 3)
            XCTAssertEqual(pfOk.emptyCount, 61)
            let afterPreflight = await rig.sent()
            XCTAssertEqual(afterPreflight, from, "requestBackupPedal must never switch or write before confirmation")
            s.backup.preflightOpen = false
            s.backup.preflightInfo = nil

            // 4. Disconnected blocks backup
            await s.disconnect()
            let pfDisc = s.requestBackupPedal()
            XCTAssertFalse(pfDisc.ok)
            XCTAssertEqual(pfDisc.code, .disconnected)
        }
    }

    func testFullMutedBackupWireOrderZeroBypassedReadsAndSHA256() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            let beforeBypassed = await rig.pedal.bypassedReads
            let fromWrite = await rig.sent()

            let res = await s.runMutedBackup()
            XCTAssertTrue(res.ok, "Expected backup ok, got phase=\(res.phase) error=\(res.error ?? "nil")")
            XCTAssertEqual(res.phase, .done)
            XCTAssertTrue(res.complete)
            XCTAssertEqual(res.counts, BackupCounts(ok: 3, empty: 61, partial: 0, failed: 0))
            XCTAssertTrue(res.originRestored)
            XCTAssertTrue(res.muteRestored)
            XCTAssertEqual(s.presetIndex, 1, "Must return to origin preset 2 (index 1)")
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertFalse(pedalMute, "Mute Guitar Output must be restored OFF")

            // Zero type-137 reads for bypassed FX!
            let afterBypassed = await rig.pedal.bypassedReads
            XCTAssertEqual(afterBypassed, beforeBypassed, "Must NEVER send type-137 reads for bypassed FX slots!")

            // Empty slots (indices 3...63) must NEVER be loaded, and origin (index 1) is reused first without extra switch!
            let loaded = await rig.pedal.loadedPresets
            XCTAssertEqual(loaded, [0, 2, 1], "Should switch to preset 1 (idx 0), preset 3 (idx 2), and back to origin 2 (idx 1)")

            // Verify exact wire order: metadata(1) -> library(76) -> mute ON(67) -> fresh confirm(65) -> first switch(29) ... -> restore origin(29) -> mute OFF(67) -> fresh confirm(65)
            let types = await rig.types(since: fromWrite)
            let idxList = try XCTUnwrap(types.firstIndex(of: 1))
            let idxLib = try XCTUnwrap(types.firstIndex(of: 76))
            let idxMuteOn = try XCTUnwrap(types.firstIndex(of: 67))
            let idxConfirmOn = try XCTUnwrap(types[idxMuteOn...].firstIndex(of: 65))
            let idxFirstSwitch = try XCTUnwrap(types.firstIndex(of: 29))
            let idxMuteOff = try XCTUnwrap(types.lastIndex(of: 67))
            let idxConfirmOff = try XCTUnwrap(types[idxMuteOff...].firstIndex(of: 65))

            XCTAssertLessThan(idxList, idxLib)
            XCTAssertLessThan(idxLib, idxMuteOn)
            XCTAssertLessThan(idxMuteOn, idxConfirmOn)
            XCTAssertLessThan(idxConfirmOn, idxFirstSwitch, "Mute ON + fresh type-65 confirmation MUST finish before first preset switch!")
            XCTAssertLessThan(idxFirstSwitch, idxMuteOff)
            XCTAssertLessThan(idxMuteOff, idxConfirmOff)

            // Verify stored backup passes SHA-256 + schema validation and preserves literal "Empty" preset name
            let backupId = try XCTUnwrap(res.backupId)
            let stored = try rig.library.getBackup(backupId: backupId)
            XCTAssertEqual(stored.backup["complete"]?.boolValue, true)
            let p3 = stored.backup["presets"]?.arrayValue?[2]
            XCTAssertEqual(p3?["status"]?.stringValue, "ok")
            XCTAssertEqual(p3?["preset"]?["name"]?.stringValue, "Empty")
            XCTAssertNil(try rig.library.interruptedBackup())
            XCTAssertNil(s.backup.interruptedMarker)
        }
    }

    func testMuteOnRejectsNonOneField16AndAbortsWithZeroSwitches() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.4, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Pedal reports field 16 = 2 (nonzero != 1) when reading settings after Mute ON write!
            await rig.pedal.mutate { $0.muteOutputsRawOverride = 2 }

            let res = await s.runMutedBackup()
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.code, "mute_unconfirmed")
            XCTAssertFalse(res.switchedAny)
            let loaded = await rig.pedal.loadedPresets
            XCTAssertTrue(loaded.isEmpty, "ZERO preset switches allowed when Mute ON is unconfirmed!")
            XCTAssertNotNil(try rig.library.interruptedBackup(), "Recovery marker MUST stay active on non-1 readback")
        }
    }

    func testDelayedPreWriteType66OnArrivingBeforeType65IsStrictlyIgnored() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.35, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Ignore Mute Output writes so pedal actually remains OFF, and hold type-65 so we can inject
            // a delayed pre-write type-66 ON strictly BEFORE type-65 completes!
            var hooks = FakePedal.Hooks()
            hooks.ignoreMuteOutputWrite = true
            await rig.pedal.setHooks(hooks)
            rig.gate.hold(65)

            let task = Task { await s.runMutedBackup() }
            try await rig.until("type 65 held at gate") { rig.gate.arrived(65) >= 1 }

            // Inject delayed pre-write type-66 reporting field 16 = 1 BEFORE type-65 completes!
            var fakeOnState = await rig.pedal.state
            fakeOnState.muteOutputs = true
            await rig.pedal.notify(type: 66, body: StateEncoder.settings(fakeOnState))
            try await Task.sleep(for: .milliseconds(40))

            // Now release type-65 so the pedal answers with its true OFF state (field 16 = 0).
            rig.gate.open(65)

            let res = await task.value
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.code, "mute_unconfirmed")
            XCTAssertFalse(res.switchedAny)
            let loaded = await rig.pedal.loadedPresets
            XCTAssertTrue(loaded.isEmpty, "Delayed pre-write type-66 ON must NEVER confirm Mute ON or allow preset switches!")
        }
    }

    func testDroppedRetryReplyInvalidatesAttempt1OffAndKeepsRecoveryMarker() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.3, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Attempt 1: pedal ignores mute write and replies OFF (raw 0).
            // Attempt 2: pedal drops type-65 replies completely!
            var hooks = FakePedal.Hooks()
            hooks.ignoreMuteOutputWrite = true
            await rig.pedal.setHooks(hooks)

            let task = Task { await s.runMutedBackup() }
            // Wait until second type-67 write (retry attempt 2) arrives, then drop type-65 replies!
            try await rig.until("attempt 2 type-67 write") { rig.gate.arrived(67) >= 2 }
            hooks.dropDeviceSettings = true
            await rig.pedal.setHooks(hooks)

            let res = await task.value
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.code, "mute_unconfirmed")
            XCTAssertFalse(res.switchedAny)
            let loaded = await rig.pedal.loadedPresets
            XCTAssertTrue(loaded.isEmpty)

            // CRITICAL INVARIANT #3: Dropped retry reply MUST invalidate attempt-1 OFF readback and KEEP recovery marker!
            let marker = try rig.library.interruptedBackup()
            XCTAssertNotNil(marker, "Dropped retry reply MUST NOT fall back to attempt-1 OFF or clear recovery marker!")
            XCTAssertEqual(marker?.state, .muteUnrestored)
            XCTAssertNotNil(s.backup.interruptedMarker)
        }
    }

    func testCheckpointFailureStillRestoresOriginAndMuteOff() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 2, presetTimeoutSeconds: 2, listTimeoutSeconds: 5, checkpointEvery: 1)
            s.backup.failCheckpointOnBackupSaveCall = 1

            let res = await s.runMutedBackup()
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.phase, .failed)
            XCTAssertEqual(res.code, "storage_write_failed")
            XCTAssertTrue(res.originRestored)
            XCTAssertTrue(res.muteRestored)
            XCTAssertEqual(s.presetIndex, 1)
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertFalse(pedalMute, "Pedal Mute Output MUST be restored OFF even after checkpoint save failure!")
            XCTAssertNil(try rig.library.interruptedBackup())
        }
    }

    func testEmptyOriginSkippedAndFailedOriginKeepsMuteOn() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // 1. Empty origin (index 5 = preset 6): must skip reloading empty origin, still restore Mute OFF
            await rig.pedal.pressFootswitch(to: 5, report: false)
            _ = await s.refreshState()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()

            let rEmpty = await s.runMutedBackup()
            XCTAssertTrue(rEmpty.ok)
            XCTAssertTrue(rEmpty.originSkippedEmpty)
            XCTAssertTrue(rEmpty.muteRestored)
            let loaded1 = await rig.pedal.loadedPresets
            XCTAssertFalse(loaded1.contains(5), "Empty origin slot must NEVER be reloaded!")
            let mute1 = await rig.pedal.state.muteOutputs
            XCTAssertFalse(mute1)

            // 2. Non-empty origin restore failure: keep Mute ON for safety + keep recovery marker!
            await rig.pedal.pressFootswitch(to: 1, report: false)
            _ = await s.refreshState()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()

            s.backup.timing = BackupTiming(muteTimeoutSeconds: 1.5, presetTimeoutSeconds: 0.4, listTimeoutSeconds: 5)
            var hooks = FakePedal.Hooks()
            hooks.failPresetLoads = [1]   // origin is index 1 (preset 2)
            await rig.pedal.setHooks(hooks)

            let rFailOrig = await s.runMutedBackup()
            XCTAssertFalse(rFailOrig.ok)
            XCTAssertEqual(rFailOrig.phase, .partial)
            XCTAssertEqual(rFailOrig.code, "origin_restore_failed")
            XCTAssertFalse(rFailOrig.originRestored)
            XCTAssertFalse(rFailOrig.muteRestored)
            let mute2 = await rig.pedal.state.muteOutputs
            XCTAssertTrue(mute2, "Mute Output MUST remain ON when origin restore fails!")
            XCTAssertNotNil(try rig.library.interruptedBackup())
        }
    }

    func testMidBackupDisconnectRecoveryBannerAndUnknownMuteGuard() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Hold type-29 so we can disconnect cleanly mid-backup right after Mute ON is confirmed!
            rig.gate.hold(29)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("first preset switch reached gate") { rig.gate.arrived(29) >= 1 }

            await s.sessionLost()
            rig.gate.open(29)

            let res = await task.value
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.phase, .interrupted)
            XCTAssertFalse(res.muteRestored)

            // Recovery banner persists after disconnect and does NOT silently unmute on reconnect!
            let marker = try XCTUnwrap(s.backup.interruptedMarker)
            XCTAssertEqual(marker.originalMuteOutput, false)
            XCTAssertFalse(s.canRestoreInterruptedMute, "Cannot restore while disconnected")

            // Reconnect session — Mute stays ON (no silent unmute!) and Restore button becomes enabled
            await s.startSession()
            try await rig.settled()
            let muteAfterReconnect = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteAfterReconnect, "Must NEVER silently unmute on reconnect!")
            XCTAssertNotNil(s.backup.interruptedMarker)
            XCTAssertTrue(s.canRestoreInterruptedMute)

            // Explicit user click restores Mute OFF and clears recovery banner
            let restored = await s.restoreInterruptedBackupMute()
            XCTAssertTrue(restored)
            let muteAfterRestore = await rig.pedal.state.muteOutputs
            XCTAssertFalse(muteAfterRestore)
            XCTAssertNil(s.backup.interruptedMarker)
            XCTAssertNil(try rig.library.interruptedBackup())

            // CRITICAL INVARIANT #7: When originalMuteOutput is unknown (nil), Restore is DISABLED AND GUARDED (ZERO mute writes!)
            let unknownMarker = BackupInterruptedMarker(
                backupId: marker.backupId,
                state: .interrupted,
                startedAt: marker.startedAt,
                updatedAt: marker.updatedAt,
                originPreset: 2,
                originalMuteOutput: nil,
                muteConfirmed: false,
                muteWasForcedOn: true,
                muteRestored: false,
                reason: "Unknown original mute state"
            )
            s.backup.interruptedMarker = unknownMarker
            XCTAssertFalse(s.canRestoreInterruptedMute, "Restore MUST be disabled when originalMuteOutput is unknown!")
            let writesBefore = await rig.sent()
            let attempted = await s.restoreInterruptedBackupMute()
            XCTAssertFalse(attempted)
            let newTypes = await rig.types(since: writesBefore)
            XCTAssertFalse(newTypes.contains(67), "ZERO mute writes allowed when originalMuteOutput is unknown!")
        }
    }

    func testCancelMidBackupRestoresOriginAndMuteOff() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Hold the first preset switch (type 29) so we can request cancel mid-backup cleanly.
            rig.gate.hold(29)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("first preset switch held") { rig.gate.arrived(29) >= 1 }

            s.cancelBackup()
            rig.gate.open(29)

            let res = await task.value
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.phase, .cancelled)
            XCTAssertFalse(res.complete)
            XCTAssertTrue(res.originRestored)
            XCTAssertTrue(res.muteRestored)
            XCTAssertEqual(s.presetIndex, 1, "Must return to origin preset 2 after cancel")
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertFalse(pedalMute, "Must restore Mute Guitar Output OFF after cancel")
            XCTAssertNil(try rig.library.interruptedBackup(), "Clean cancel with confirmed mute restore clears recovery marker")
            XCTAssertNil(s.backup.interruptedMarker)
        }
    }
}
