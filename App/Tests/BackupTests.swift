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

    /// The Library list was only read again while its tab was open: a backup made from the Editor tab was missing there.
    func testAFinishedBackupIsInTheLibraryListWhicheverTabIsOpen() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            await s.localLibrary.refreshAll()   // the Library tab was open before
            XCTAssertTrue(s.localLibrary.loaded)
            XCTAssertEqual(s.localLibrary.backups.count, 0)
            s.tab = .editor
            for sheet in [true, false] {
                let res = await s.runMutedBackup(presentResultSheet: sheet)
                let id = try XCTUnwrap(res.backupId)
                try await rig.until("the backup in the list", seconds: 3) { s.localLibrary.backups.contains { $0.backupId == id } }
                s.backup.result = nil
            }
            XCTAssertEqual(s.localLibrary.backups.count, 2)
            try await rig.until("idle") { !s.localLibrary.loading }
        }
    }

    func testMuteOnRejectsNonOneField16AndAbortsWithZeroSwitches() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.4, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Part 1: Pre-backup fresh read returns field 16 = 2 (nonzero != 1) -> aborts with ZERO switches and ZERO mute writes!
            await rig.pedal.mutate { $0.muteOutputsRawOverride = 2 }
            let preRes = await s.runMutedBackup()
            XCTAssertFalse(preRes.ok)
            XCTAssertEqual(preRes.code, "mute_unconfirmed")
            XCTAssertFalse(preRes.switchedAny)
            let preLoaded = await rig.pedal.loadedPresets
            XCTAssertTrue(preLoaded.isEmpty, "ZERO preset switches allowed when pre-backup Mute readback is non-1!")

            // Part 2: Pre-backup fresh read returns 0, then post-write Mute ON readback returns 2 (nonzero != 1) ->
            // aborts with ZERO switches AND keeps recovery marker active!
            await rig.pedal.mutate { $0.muteOutputsRawOverride = nil }
            await s.readMonitoring()
            try await rig.settled()
            rig.gate.forget()
            rig.gate.hold(67)
            let postTask = Task { await s.runMutedBackup() }
            try await rig.until("type 67 held") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.mutate { $0.muteOutputsRawOverride = 2 }
            rig.gate.open(67)

            let res = await postTask.value
            XCTAssertFalse(res.ok)
            XCTAssertEqual(res.code, "mute_unconfirmed")
            XCTAssertFalse(res.switchedAny)
            let loaded = await rig.pedal.loadedPresets
            XCTAssertTrue(loaded.isEmpty, "ZERO preset switches allowed when post-write Mute ON readback is non-1!")
            XCTAssertNotNil(try rig.library.interruptedBackup(), "Recovery marker MUST stay active on non-1 post-write readback")
        }
    }

    func testDelayedPreWriteType66OnArrivingBeforeType65IsStrictlyIgnored() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.35, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Ignore Mute Output writes so pedal actually remains OFF. Wait for type-67 Mute ON write,
            // then hold the post-write type-65 so we can inject a delayed pre-write type-66 ON strictly BEFORE type-65 completes!
            var hooks = FakePedal.Hooks()
            hooks.ignoreMuteOutputWrite = true
            await rig.pedal.setHooks(hooks)
            rig.gate.forget()
            rig.gate.hold(67)

            let task = Task { await s.runMutedBackup() }
            try await rig.until("type 67 reached gate") { rig.gate.arrived(67) >= 1 }
            let type65BeforeWrite = rig.gate.arrived(65)
            rig.gate.hold(65)
            rig.gate.open(67)
            try await rig.until("post-write type 65 held at gate") { rig.gate.arrived(65) > type65BeforeWrite }

            // Inject delayed pre-write type-66 reporting field 16 = 1 BEFORE post-write type-65 completes!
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

            // Hold attempt 1 briefly so we can re-arm hold(67) BEFORE attempt 2 sends its post-write type-65!
            rig.gate.forget()
            rig.gate.hold(67)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("attempt 1 type-67 write") { rig.gate.arrived(67) >= 1 }
            rig.gate.open(67)
            // Wait until attempt 1's post-write type-65 starts (1 pre-backup + 1 attempt-1 = 2), then hold attempt 2's type-67!
            try await rig.until("attempt 1 post-write type-65") { rig.gate.arrived(65) >= 2 }
            rig.gate.hold(67)
            try await rig.until("attempt 2 type-67 write held") { rig.gate.arrived(67) >= 2 }
            hooks.dropDeviceSettings = true
            await rig.pedal.setHooks(hooks)
            rig.gate.open(67)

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

    // MARK: - Astra Review Regression Tests (P0 #1, #2, #3 & P1 #4, #5)

    /// P0 (1): Settings mute write MUST be blocked during backup, AND if pedal unmutes externally mid-scan,
    /// backup MUST abort immediately with ZERO further preset switches!
    func testP0_1_SettingsUnmuteBlockedAndExternalUnmuteAbortsScan() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Hold first preset switch so backup is actively inside SCAN_PRESETS
            rig.gate.hold(29)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("entered scan with type 29 held") { rig.gate.arrived(29) >= 1 }

            // 1. Settings setMute(.outputs, false) MUST be ignored while backup is running!
            let writesBefore = await rig.sent()
            s.setMute(.outputs, false)
            try await Task.sleep(for: .milliseconds(30))
            let muteWrites = await rig.types(since: writesBefore).filter { $0 == 67 }
            XCTAssertTrue(muteWrites.isEmpty, "Settings setMute(.outputs, false) MUST be blocked while backup is running!")

            // 2. Simulate external pedal-side unmute (unsolicited type 66 with muteOutputs = false) mid-scan!
            await rig.pedal.mutate { $0.muteOutputs = false }
            let unmutedSettings = await StateEncoder.settings(rig.pedal.state)
            await rig.pedal.notify(type: 66, body: unmutedSettings)
            try await rig.until("store saw external unmute") { s.monitor.reportedOutputsRaw == 0 }

            rig.gate.open(29)
            let res = await task.value

            XCTAssertFalse(res.ok, "Backup MUST abort when Mute Guitar Output leaves confirmed ON during scan!")
            // Should NOT continue switching to preset 3 (index 2) after external unmute!
            let loaded = await rig.pedal.loadedPresets
            XCTAssertFalse(loaded.contains(2), "Must NOT keep switching presets after Mute Output turned OFF mid-scan!")
        }
    }

    /// P0 (2): Delivered preset switch with lost type-30 reply MUST NOT trust cached origin to unmute on wrong preset!
    func testP0_2_DeliveredSwitchWithLostReplyDoesNotTrustCachedOriginToUnmute() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            // 2-preset pedal (slots 1 & 2 only; origin = 2): ONLY switch is to preset 1 (index 0).
            // FakePedal delivers the switch (pedal ACTUALLY moves to index 0!) while dropping type-30 reply.
            // Store's cached state still thinks it is on origin (index 1) even though pedal moved to index 0!
            await rig.pedal.mutate { st in
                for i in 0..<64 { st.presetNames[i] = "" }
                st.presetNames[0] = "Clean One"
                st.presetNames[1] = "Lead Two"
                st.presetIndex = 1
                st.muteOutputs = false
                st.muteOutputsRawOverride = nil
                st.dirty = false
            }
            await rig.pedal.rememberPresets()
            _ = await s.readTheList()
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()

            s.backup.timing = BackupTiming(muteTimeoutSeconds: 1.0, presetTimeoutSeconds: 0.35, listTimeoutSeconds: 5)
            var hooks = FakePedal.Hooks()
            hooks.failPresetLoads = [0, 1]
            await rig.pedal.setHooks(hooks)

            let res = await s.runMutedBackup()
            // Pedal actually moved to index 0 while reply dropped; cached origin MUST NOT authorize unmuting!
            XCTAssertFalse(res.ok)
            XCTAssertFalse(res.originRestored, "Must NEVER trust cached origin after a delivered switch whose reply dropped!")
            XCTAssertFalse(res.muteRestored, "Must NEVER unmute when origin cannot be freshly confirmed!")
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMute, "Pedal Mute Output MUST remain ON for safety!")
            XCTAssertNotNil(try rig.library.interruptedBackup())
        }
    }

    /// P0 (3): Fresh dirty edits OR changed origin preset occurring before switches MUST abort with ZERO switches!
    func testP0_3_FreshDirtyOrChangedOriginBeforeSwitchesAbortsWithZeroSwitches() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Case A: Pedal becomes dirty on hardware while metadata/mute is in flight (before first type-29 switch)
            rig.gate.hold(67)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("mute write reached gate") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 210) // makes pedal dirty on hardware!
            rig.gate.open(67)

            let resA = await taskA.value
            XCTAssertFalse(resA.ok, "Backup must abort when pedal becomes dirty before switching!")
            XCTAssertFalse(resA.switchedAny)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty, "ZERO preset switches allowed when pedal became dirty before switches!")
            let muteA = await rig.pedal.state.muteOutputs
            XCTAssertFalse(muteA, "Mute must still be cleanly restored OFF after pre-switch abort!")

            // Clean up dirty state for Case B
            _ = await s.discardEdits()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()
            rig.gate.forget()

            // Case B: User presses hardware footswitch to another preset (index 0) before switches start!
            rig.gate.hold(67)
            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("mute write reached gate (case B)") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.pressFootswitch(to: 0, report: true)
            rig.gate.open(67)

            let resB = await taskB.value
            XCTAssertFalse(resB.ok, "Backup must abort when origin preset changed on pedal before switching!")
            XCTAssertFalse(resB.switchedAny)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedB.isEmpty, "ZERO preset switches allowed when origin preset changed before switches!")
        }
    }

    /// P1 (4): Stale cached OFF on PedalStore when pedal is actually muted ON must NOT unmute the pedal!
    func testP1_4_StaleCachedOffOnStoreDoesNotUnmutePedal() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Pedal is actually muted ON on hardware, while store's cached monitor still thinks it is OFF!
            await rig.pedal.mutate { $0.muteOutputs = true }
            XCTAssertEqual(s.monitor.reportedOutputsRaw, 0)

            let res = await s.runMutedBackup()
            XCTAssertTrue(res.ok)
            XCTAssertEqual(res.originalMuteOutput, true)
            XCTAssertFalse(res.muteWasForcedOn)
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMute, "Originally muted pedal MUST stay muted ON after backup!")
        }
    }

    /// P1 (5): Unresolved recovery marker from an earlier backup MUST block a new backup from clearing it!
    func testP1_5_UnresolvedRecoveryMarkerBlocksNewBackupFromClearingIt() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Seed an unresolved recovery marker from an earlier interrupted run
            let earlier = try rig.library.createBackup(startedAt: Date(timeIntervalSince1970: 1_766_312_130))
            let marker = BackupInterruptedMarker(
                backupId: earlier.backupId,
                state: .muteUnrestored,
                startedAt: "2026-12-21T10:15:30Z",
                updatedAt: "2026-12-21T10:15:35Z",
                originPreset: 2,
                originalMuteOutput: false,
                muteConfirmed: true,
                muteWasForcedOn: true,
                muteRestored: false,
                reason: "Mute was not restored after earlier backup"
            )
            _ = try rig.library.saveBackup(backupId: earlier.backupId, manifest: earlier.manifest, interruptedMarker: .set(marker))
            s.refreshBackupRecoveryBanner()

            // Attempting a new backup MUST be refused until the unresolved marker is resolved/dismissed!
            let pf = s.requestBackupPedal()
            XCTAssertFalse(pf.ok, "Pre-flight MUST refuse starting a new backup while an unresolved recovery marker exists!")
            let res = await s.runMutedBackup()
            XCTAssertFalse(res.ok)
            XCTAssertFalse(res.switchedAny)
            let stillThere = try rig.library.interruptedBackup()
            XCTAssertEqual(stillThere?.backupId, earlier.backupId, "Unresolved earlier recovery marker MUST remain intact!")
        }
    }

    // MARK: - Astra Round-2 Regression Tests (P0 #1, P0 #2)

    /// Round-2 P0 (1): If an external Mute OFF report OR a new dirty edit arrives during a lost type-30 reply,
    /// `loadAndSettlePreset` MUST NOT send a second retry type-29 switch!
    func testR2_P0_1_LostType30WithExternalUnmuteOrDirtyDoesNotRetryType29() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 1.0, presetTimeoutSeconds: 0.4, listTimeoutSeconds: 5)

            // Case A: Drop type-30 reply on preset 1 (index 0); inject unsolicited Mute OFF report before retry!
            var hooks = FakePedal.Hooks()
            hooks.failPresetLoads = [0]
            await rig.pedal.setHooks(hooks)

            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("first type 29 sent (Case A)") { await rig.pedal.loadedPresets.count >= 1 }
            await rig.pedal.mutate { $0.muteOutputs = false }
            let unmutedSettings = await StateEncoder.settings(rig.pedal.state)
            await rig.pedal.notify(type: 66, body: unmutedSettings)
            try await rig.until("store saw external unmute") { s.monitor.reportedOutputsRaw == 0 }

            let resA = await taskA.value
            XCTAssertFalse(resA.ok)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertEqual(loadedA, [0], "Must NOT send a retry type-29 switch after Mute Output turned OFF during lost type-30 reply! Got: \(loadedA)")

            // Clear recovery marker and reset pedal to clean origin preset 2 (index 1) for Case B.
            if let id = resA.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.setHooks(FakePedal.Hooks())
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()

            // Case B: Drop type-30 reply on preset 1 (index 0); inject hardware knob turn (dirty!) before retry!
            await rig.pedal.setHooks(hooks)
            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("first type 29 sent (Case B)") { await rig.pedal.loadedPresets.count >= 1 }
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 200)
            try await rig.until("store saw dirty edit") { s.dirty }

            let resB = await taskB.value
            XCTAssertFalse(resB.ok)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertEqual(loadedB, [0], "Must NOT send a retry type-29 switch after pedal became dirty during lost type-30 reply! Got: \(loadedB)")
        }
    }

    /// Round-2 P0 (2): Cleanup MUST ONLY switch back to origin when `switchedAny == true` AND Mute is confirmed ON AND `!dirty`!
    /// Case A: Cancel + hardware preset change while `switchedAny == false` MUST send ZERO type-29 switches!
    /// Case B: New dirty edit after `switchedAny == true` MUST block cleanup origin switch AND keep Mute ON + recovery marker!
    func testR2_P0_2_CancelWithHardwarePresetChangeAndSwitchedAnyFalseSendsZeroSwitches() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Case A: Force expression read (type 60) while settling origin preset 2 (index 1), hold type 60,
            // then cancel AND simulate hardware footswitch change to preset 1 (index 0) while switchedAny == false!
            s.expression = nil
            s.expressionPreset = nil
            rig.gate.forget()
            rig.gate.hold(60)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("type 60 reached gate during origin settle") { rig.gate.arrived(60) >= 1 }
            let loadedBeforeCancel = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedBeforeCancel.isEmpty, "Origin settle must not have switched presets yet")
            s.cancelBackup()
            await rig.pedal.pressFootswitch(to: 0, report: true)
            try await rig.until("store received pedal footswitch change") { s.loads.loading }
            rig.gate.open(60)

            let resA = await taskA.value
            XCTAssertFalse(resA.ok)
            XCTAssertFalse(resA.switchedAny)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty, "Cleanup MUST NOT send a type-29 switch when switchedAny == false and user changed preset on hardware! Got: \(loadedA)")
            XCTAssertFalse(resA.muteRestored, "Must NOT unmute blindly when hardware switched presets away from origin!")
            let pedalMuteA = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMuteA, "Pedal MUST remain safely muted ON when hardware changed preset!")

            // Reset clean pedal at origin preset 2 (index 1) for Case B
            if let id = resA.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()

            // Case B: After switching to preset 1 (index 0) (`switchedAny == true`), hold type 60, inject dirty edit,
            // and cancel. Cleanup MUST NOT send an origin-restore type-29 switch over unsaved edits and MUST NOT unmute blindly!
            // Keep origin preset 2's expression populated so origin settles immediately and type-60 fires on preset 0!
            s.expression = ExpressionAssignments()
            s.expressionPreset = 1
            rig.gate.forget()
            rig.gate.hold(60)
            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("switched to preset 0 and settling expression") {
                (await rig.pedal.loadedPresets) == [0] && rig.gate.arrived(60) >= 1
            }
            await rig.pedal.turnOnPedal(.amp(.gain), raw: 210)
            try await rig.until("store saw dirty edit during scan") { s.dirty }
            s.cancelBackup()
            rig.gate.open(60)

            let resB = await taskB.value
            XCTAssertFalse(resB.ok)
            XCTAssertTrue(resB.switchedAny)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertEqual(loadedB, [0], "Cleanup MUST NOT send origin-restore type-29 switch when pedal is dirty! Got: \(loadedB)")
            XCTAssertFalse(resB.originRestored)
            XCTAssertFalse(resB.muteRestored, "Must NOT unmute blindly when origin could not be safely restored due to dirty edits!")
            let pedalMuteB = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMuteB, "Pedal MUST remain safely muted ON when dirty edits prevented origin restore!")
            let markerB = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerB, "Recovery marker MUST remain active when dirty edits prevented origin restore and unmute!")
        }
    }

    // MARK: - Astra Round-3 Regression Tests (P0 #1, P1 #2)

    /// Round-3 P0 (1): Fresh origin mismatch (`report: false`), empty-origin bypass, and OFF-retry origin change
    /// MUST all fail closed with ZERO OFF writes (or zero retry OFF write) and retained recovery marker!
    func testR3_P0_1_SilentOriginChangeEmptyOriginAndOffRetryFailClosedWithZeroOffWrites() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Case A: Non-empty origin (Preset 2 = index 1). Silent hardware switch (`report: false`) while Mute ON is in flight!
            s.monitor.written.removeAll()
            rig.gate.forget()
            rig.gate.hold(67)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("mute ON reached gate (Case A)") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.pressFootswitch(to: 0, report: false)
            rig.gate.open(67)

            let resA = await taskA.value
            XCTAssertFalse(resA.ok, "Backup must fail closed on silent origin_changed!")
            XCTAssertFalse(resA.switchedAny)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty, "ZERO preset switches allowed on silent origin_changed!")
            let offWritesA = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesA.isEmpty, "ZERO Mute OFF writes allowed on silent origin_changed! Got: \(s.monitor.written)")
            let muteA = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteA, "Pedal MUST remain safely muted ON after silent origin_changed!")
            let markerA = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerA, "Recovery marker MUST be retained after silent origin_changed!")

            // Reset clean pedal to EMPTY origin (Preset 6 = index 5) for Case B (empty-origin bypass regression)
            if let id = resA.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.mutate { $0.presetIndex = 5; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()
            s.monitor.written.removeAll()

            // Case B: Empty origin (Preset 6 = index 5). Silent hardware switch to non-empty Preset 1 (`report: false`)!
            rig.gate.forget()
            rig.gate.hold(67)
            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("mute ON reached gate (Case B)") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.pressFootswitch(to: 0, report: false)
            rig.gate.open(67)

            let resB = await taskB.value
            XCTAssertFalse(resB.ok, "Empty-origin backup must fail closed on silent origin_changed!")
            XCTAssertFalse(resB.switchedAny)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedB.isEmpty, "ZERO preset switches allowed on empty-origin silent origin_changed!")
            let offWritesB = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesB.isEmpty, "ZERO Mute OFF writes allowed on empty-origin bypass! Got: \(s.monitor.written)")
            let muteB = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteB, "Pedal MUST remain safely muted ON on empty-origin silent origin_changed!")
            let markerB = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerB, "Recovery marker MUST be retained on empty-origin silent origin_changed!")

            // Reset clean pedal to non-empty origin (Preset 2 = index 1) for Case C (OFF retry revalidation)
            if let id = resB.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()
            s.monitor.written.removeAll()
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 0.4, presetTimeoutSeconds: 2, listTimeoutSeconds: 5)

            // Case C: Attempt 0 of Mute OFF loses its type-66 readback, AND hardware silently switches to Preset 1
            // before attempt 1 OFF retry -> retry MUST revalidate state and send ZERO second OFF write!
            rig.gate.forget()
            let taskC = Task { await s.runMutedBackup() }
            try await rig.until("origin restored and Mute OFF about to confirm") {
                let loaded = await rig.pedal.loadedPresets
                return loaded == [0, 2, 1]
            }
            rig.gate.forget()
            rig.gate.hold(65)
            try await rig.until("Mute OFF attempt-0 post-write type 65 hit gate") { rig.gate.arrived(65) >= 1 }
            var dropHooks = FakePedal.Hooks()
            dropHooks.dropDeviceSettings = true
            await rig.pedal.setHooks(dropHooks)
            await rig.pedal.pressFootswitch(to: 0, report: false)
            rig.gate.open(65)

            let resC = await taskC.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resC.ok)
            XCTAssertFalse(resC.muteRestored)
            let offWritesC = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertEqual(offWritesC.count, 1, "OFF retry MUST revalidate origin/state and send ZERO second OFF write after silent preset change! Got: \(s.monitor.written)")
            let markerC = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerC, "Recovery marker MUST be retained when OFF retry aborts due to changed origin!")
        }
    }

    /// Round-3 P1 (2):
    /// Case A: Cancel arriving during preSwitchSafetyCheck stateRequest MUST result in ZERO preset switches!
    /// Case B: Cancel arriving during originRestore attempt 0 (whose reply drops) MUST NOT send a retry type-29
    /// and MUST fail closed (ZERO OFF writes, recovery marker retained)!
    func testR3_P1_2_CancelDuringPreSwitchStateRequestAndCancelledOriginRetryFailClosed() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Case A: Hold type 1 (`preSwitchSafetyCheck` stateRequest) after Mute ON is confirmed, then cancel!
            rig.gate.forget()
            rig.gate.hold(67)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("mute ON reached gate") { rig.gate.arrived(67) >= 1 }
            rig.gate.forget()
            rig.gate.hold(1)
            rig.gate.open(67)
            try await rig.until("preSwitchSafetyCheck stateRequest reached gate") { rig.gate.arrived(1) >= 1 }
            s.cancelBackup()
            rig.gate.open(1)

            let resA = await taskA.value
            XCTAssertFalse(resA.ok)
            XCTAssertEqual(resA.phase, .cancelled)
            XCTAssertFalse(resA.switchedAny)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty, "ZERO preset switches allowed after cancel during preSwitchSafetyCheck stateRequest! Got: \(loadedA)")

            // Reset clean pedal for Case B
            if let id = resA.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()
            s.monitor.written.removeAll()
            s.backup.timing = BackupTiming(muteTimeoutSeconds: 1.0, presetTimeoutSeconds: 0.4, listTimeoutSeconds: 5)

            // Case B: Drop type-30 reply on origin restore (index 1); cancel during attempt 0 -> ZERO retry type-29,
            // ZERO Mute OFF write, pedal stays muted ON, recovery marker retained!
            var hooks = FakePedal.Hooks()
            hooks.failPresetLoads = [1]
            await rig.pedal.setHooks(hooks)

            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("origin restore attempt 0 sent") {
                (await rig.pedal.loadedPresets) == [0, 2, 1]
            }
            s.cancelBackup()

            let resB = await taskB.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resB.ok)
            XCTAssertFalse(resB.originRestored)
            XCTAssertFalse(resB.muteRestored)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertEqual(loadedB, [0, 2, 1], "Cancelled origin retry MUST NOT send a second type-29 switch! Got: \(loadedB)")
            let offWritesB = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesB.isEmpty, "Cancelled origin retry MUST fail closed with ZERO Mute OFF writes! Got: \(s.monitor.written)")
            let muteB = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteB, "Pedal MUST stay safely muted ON when origin restore retry is cancelled!")
            let markerB = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerB, "Recovery marker MUST be retained when origin restore retry is cancelled!")
        }
    }

    // MARK: - Astra Round-4 Regression Tests (P0 #1, P0 #2)

    /// Round-4 P0 (1): A late type-2 origin reply from a timed-out earlier request arriving after a silent preset change
    /// MUST be rejected by `stateFromNow` at BOTH preSwitchSafetyCheck AND Mute OFF revalidation, with ZERO OFF write
    /// and retained recovery marker!
    func testR4_P0_1_LateType2OriginReplyFromTimedOutRequestRejectedWithZeroOffWrite() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            let staleOriginBody = await StateEncoder.dump(rig.pedal.state, withLists: false)

            // Part A: preSwitchSafetyCheck — seed 2 timed-out state requests (readAll consumes 1, leaving 1 outstanding!)
            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            await rig.pedal.setHooks(FakePedal.Hooks())

            s.monitor.written.removeAll()
            rig.gate.forget()
            rig.gate.hold(67)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("mute ON reached gate") { rig.gate.arrived(67) >= 1 }
            rig.gate.forget()
            rig.gate.hold(1)
            rig.gate.open(67)
            try await rig.until("preSwitchSafetyCheck state request hit gate") { rig.gate.arrived(1) >= 1 }

            // Hardware silently changes to Preset 1 (index 0), then the late type-2 origin reply from the timed-out request arrives!
            await rig.pedal.pressFootswitch(to: 0, report: false)
            await rig.pedal.notify(type: 2, body: staleOriginBody)
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(1)

            let resA = await taskA.value
            XCTAssertFalse(resA.ok, "Late type-2 origin reply from timed-out earlier request MUST be rejected!")
            XCTAssertFalse(resA.switchedAny, "ZERO preset switches allowed after rejecting late type-2 origin reply!")
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty, "ZERO preset switches allowed! Got: \(loadedA)")
            let offWritesA = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesA.isEmpty, "ZERO Mute OFF writes allowed! Got: \(s.monitor.written)")
            let muteA = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteA, "Pedal MUST remain safely muted ON!")
            let markerA = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerA, "Recovery marker MUST be retained!")

            // Part B: Direct Mute OFF revalidation (`setAndConfirmMuteOutput` line 301) with 1 timed-out earlier state request
            if let id = resA.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            s.refreshBackupRecoveryBanner()
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = true; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            let staleOriginBodyB = await StateEncoder.dump(rig.pedal.state, withLists: false)

            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            await rig.pedal.setHooks(FakePedal.Hooks())

            let writesBeforeB = await rig.sent()
            rig.gate.forget()
            rig.gate.hold(1)
            let offTaskB = Task {
                await s.setAndConfirmMuteOutput(false, timeout: 1.5, retries: 1, expectedPresetForUnmute: 2, allowDirtyForUnmute: false)
            }
            try await rig.until("Mute OFF revalidation state request hit gate") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.pressFootswitch(to: 0, report: false)
            await rig.pedal.notify(type: 2, body: staleOriginBodyB)
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(1)

            let resB = await offTaskB.value
            XCTAssertFalse(resB.confirmed, "Late type-2 origin reply MUST be rejected before Mute OFF write!")
            let deliveredB = await rig.types(since: writesBeforeB)
            XCTAssertFalse(deliveredB.contains(67), "ZERO type-67 OFF write may be delivered after late type-2 origin reply! Got: \(deliveredB)")
            let muteB = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteB, "Pedal MUST remain safely muted ON!")
        }
    }

    /// Round-4 P0 (2): A reported hardware footswitch change while the first automatic Mute OFF write is held before delivery
    /// MUST cancel the queued/held OFF write via `expectedGeneration` BEFORE transmission (zero OFF delivered, marker retained)!
    func testR4_P0_2_ReportedFootswitchChangeCancelsHeldAutomaticMuteOffBeforeDelivery() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Let Mute ON complete, then hold type 67 to catch the FIRST automatic Mute OFF write right before delivery!
            rig.gate.forget()
            rig.gate.hold(67)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("Mute ON hit gate") { rig.gate.arrived(67) >= 1 }
            rig.gate.open(67)
            try await rig.until("Mute ON confirmed on pedal") { await rig.pedal.state.muteOutputs == true }

            rig.gate.forget()
            rig.gate.hold(67)
            try await rig.until("first automatic Mute OFF write held at gate") { rig.gate.arrived(67) >= 1 }
            let writesBeforeOff = await rig.sent()

            // Reported footswitch preset change arrives while Mute OFF write is held before delivery!
            await rig.pedal.pressFootswitch(to: 0, report: true)
            // Wait briefly for Session to process type-29 report & cancel the in-flight preset-scoped write, then open gate.
            try await rig.until("store saw reported footswitch change") { s.loads.loading || s.presetIndex == 0 }
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(67)

            let res = await task.value
            XCTAssertFalse(res.ok, "Backup must fail closed when reported footswitch cancels Mute OFF!")
            XCTAssertFalse(res.muteRestored, "Mute must NOT be reported restored when OFF was cancelled!")
            let deliveredAfterHold = await rig.types(since: writesBeforeOff)
            XCTAssertFalse(deliveredAfterHold.contains(67), "ZERO type-67 OFF write may be delivered to pedal after reported footswitch change! Got: \(deliveredAfterHold)")
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMute, "Pedal MUST stay safely muted ON after cancelled OFF write!")
            let marker = try rig.library.interruptedBackup()
            XCTAssertNotNil(marker, "Recovery marker MUST be retained after cancelled OFF write!")
        }
    }

    // MARK: - Astra Round-5 Regression Tests (P0 #1, P1 #2)

    /// Round-5 P0 (1): Reverse-order twin of Round-4 P0 (1): with 1 outstanding state request, if the FRESH
    /// changed-preset reply arrives FIRST and the DELAYED old origin reply arrives SECOND, `statesFromNow` MUST
    /// fail closed (rejected, ZERO OFF write, pedal stays muted ON, recovery marker retained)!
    func testR5_P0_1_ReverseOrderFreshChangedThenLateOriginReplyRejectedWithZeroOffWrite() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            let staleOriginBody = await StateEncoder.dump(rig.pedal.state, withLists: false)

            // Part A: Direct Mute OFF revalidation (`setAndConfirmMuteOutput` line 304) — fresh changed-preset reply FIRST,
            // delayed stale origin reply SECOND!
            await rig.pedal.mutate { $0.muteOutputs = true }
            await s.readMonitoring()
            try await rig.settled()

            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            // Seed 1 timed-out earlier state request (`statesAsked.count == 1`). Keep `dropStateReads = true` so the test
            // delivers BOTH replies in exact reverse order!
            _ = try? await s.session?.requestState(timeout: 0.12)

            await rig.pedal.pressFootswitch(to: 0, report: false)
            let freshChangedBody = await StateEncoder.dump(rig.pedal.state, withLists: false)

            let writesBeforeA = await rig.sent()
            rig.gate.forget()
            let offTask = Task {
                await s.setAndConfirmMuteOutput(false, timeout: 2.0, retries: 1, expectedPresetForUnmute: 2, allowDirtyForUnmute: false)
            }
            try await rig.until("stateFromNow call 1 sent") { rig.gate.arrived(1) >= 1 }
            // 1. Fresh changed-preset reply arrives FIRST!
            await rig.pedal.notify(type: 2, body: freshChangedBody)
            try await rig.until("stateFromNow call 2 sent") { rig.gate.arrived(1) >= 2 }
            // 2. Delayed stale origin reply arrives SECOND!
            await rig.pedal.notify(type: 2, body: staleOriginBody)

            let resA = await offTask.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resA.confirmed, "Reverse-order fresh-changed then delayed-origin replies MUST be rejected!")
            let deliveredA = await rig.types(since: writesBeforeA)
            XCTAssertFalse(deliveredA.contains(67), "ZERO type-67 OFF write allowed on reverse-order reply mismatch! Got: \(deliveredA)")
            let muteA = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteA, "Pedal MUST remain safely muted ON!")

            // Part B: Full backup flow (`preSwitchSafetyCheck`) — reverse-order replies reject with ZERO switches,
            // ZERO OFF writes, and retained recovery marker!
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = false; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()
            await rig.pedal.clearLoadedPresets()
            s.monitor.written.removeAll()
            let staleOriginBodyB = await StateEncoder.dump(rig.pedal.state, withLists: false)

            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            await rig.pedal.setHooks(FakePedal.Hooks())

            rig.gate.forget()
            rig.gate.hold(67)
            let taskB = Task { await s.runMutedBackup() }
            try await rig.until("mute ON hit gate") { rig.gate.arrived(67) >= 1 }
            // Enable dropStateReads now (after readAll finished) so we control BOTH preSwitchSafetyCheck replies!
            await rig.pedal.setHooks(dropHooks)
            rig.gate.forget()
            rig.gate.open(67)

            try await rig.until("preSwitch call 1 sent") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.pressFootswitch(to: 0, report: false)
            let freshChangedBodyB = await StateEncoder.dump(rig.pedal.state, withLists: false)
            // 1. Fresh changed-preset reply arrives FIRST!
            await rig.pedal.notify(type: 2, body: freshChangedBodyB)
            try await rig.until("preSwitch call 2 sent") { rig.gate.arrived(1) >= 2 }
            // 2. Delayed stale origin reply arrives SECOND!
            await rig.pedal.notify(type: 2, body: staleOriginBodyB)

            let resB = await taskB.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resB.ok, "Reverse-order replies in preSwitchSafetyCheck MUST fail closed!")
            XCTAssertFalse(resB.switchedAny)
            let loadedB = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedB.isEmpty, "ZERO preset switches allowed! Got: \(loadedB)")
            let offWritesB = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesB.isEmpty, "ZERO Mute OFF writes allowed! Got: \(s.monitor.written)")
            let muteB = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteB, "Pedal MUST remain safely muted ON!")
            let markerB = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerB, "Recovery marker MUST be retained!")
        }
    }

    /// Round-5 P1 (2): A held automatic Mute OFF write cancelled by a reported footswitch that reloads the SAME preset
    /// MUST propagate `TransportError.presetChanged` (even though `w.sent` was already true) and send ZERO second OFF attempt!
    func testR5_P1_2_HeldAutomaticMuteOffCancelledBySamePresetFootswitchReloadSendsZeroRetry() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            s.monitor.written.removeAll()

            // Let Mute ON complete, then hold type 67 to catch the FIRST automatic Mute OFF write right before delivery!
            rig.gate.forget()
            rig.gate.hold(67)
            let task = Task { await s.runMutedBackup() }
            try await rig.until("Mute ON hit gate") { rig.gate.arrived(67) >= 1 }
            rig.gate.open(67)
            try await rig.until("Mute ON confirmed on pedal") { await rig.pedal.state.muteOutputs == true }

            rig.gate.forget()
            rig.gate.hold(67)
            try await rig.until("first automatic Mute OFF write held at gate") { rig.gate.arrived(67) >= 1 }
            let writesBeforeOff = await rig.sent()

            // Reported footswitch reloads the SAME preset (index 1 = Preset 2)!
            await rig.pedal.pressFootswitch(to: 1, report: true)
            try await rig.until("store saw same-preset footswitch reload") { s.loads.loading }
            try? await Task.sleep(for: .milliseconds(30))
            rig.gate.open(67)

            let res = await task.value
            XCTAssertFalse(res.ok, "Backup must fail closed when same-preset footswitch cancels held Mute OFF!")
            XCTAssertFalse(res.muteRestored, "Mute must NOT be restored after held Mute OFF was cancelled!")
            XCTAssertTrue(
                s.log.contains(where: { $0.contains("cancelled before transmission: preset changed") }),
                "Cancelled held write MUST throw TransportError.presetChanged instead of falling through to retry as notConnected! Log: \(s.log.suffix(8))"
            )
            XCTAssertFalse(
                s.log.contains(where: { $0.contains("Backup Mute Guitar Output write failed:") }),
                "Held write cancellation must NOT fall into generic retry catch! Log: \(s.log.suffix(8))"
            )
            let offAttempts = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertEqual(offAttempts.count, 1, "ZERO second OFF attempt allowed when held Mute OFF is cancelled by same-preset footswitch reload! Got: \(s.monitor.written)")
            let deliveredAfterHold = await rig.types(since: writesBeforeOff)
            XCTAssertFalse(deliveredAfterHold.contains(67), "ZERO type-67 OFF write may be delivered to pedal! Got: \(deliveredAfterHold)")
            let pedalMute = await rig.pedal.state.muteOutputs
            XCTAssertTrue(pedalMute, "Pedal MUST remain safely muted ON!")
            let marker = try rig.library.interruptedBackup()
            XCTAssertNotNil(marker, "Recovery marker MUST be retained!")

            // Direct Session primitive verification: held writeMonitoring cancelled by same-preset footswitch reload
            // MUST throw TransportError.presetChanged (NOT TransportError.notConnected)!
            if let id = res.backupId { try rig.library.clearInterruptedBackup(backupId: id, dismissed: true) }
            try await rig.settled()
            let session = try XCTUnwrap(s.session)
            let gen = await session.currentPresetGeneration
            rig.gate.forget()
            rig.gate.hold(67)
            let directTask = Task {
                try await session.writeMonitoring(.outputs, on: false, timeout: 2.0, expectedGeneration: gen)
            }
            try await rig.until("direct writeMonitoring held at gate") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.pressFootswitch(to: 1, report: true)
            do {
                _ = try await directTask.value
                XCTFail("Expected TransportError.presetChanged when held writeMonitoring is cancelled by same-preset reload")
            } catch TransportError.presetChanged {
                // Expected!
            } catch {
                XCTFail("Expected TransportError.presetChanged, got: \(error)")
            }
            rig.gate.open(67)
        }
    }

    // MARK: - Astra Round-6 Regression Tests (P1 #1, P1 #2)

    /// Round-6 P1 (1): When observed `statesFromNow` replies conflict (`[staleCleanPresetB, freshDirtyOriginA]`),
    /// neither `preSwitchSafetyCheck` nor `setAndConfirmMuteOutput` may apply the stale clean mismatch and clear
    /// dirty protection — dirty protection MUST be retained and state must fail closed!
    func testR6_P1_1_ConflictingCleanMismatchAndDirtyOriginRepliesRetainDirtyProtection() async throws {
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)

            // Build stale clean Preset B (index 0, dirty: false) and fresh dirty Origin A (index 1, dirty: true)
            var stateCleanB = await rig.pedal.state
            stateCleanB.presetIndex = 0
            stateCleanB.dirty = false
            let staleCleanPresetB = StateEncoder.dump(stateCleanB, withLists: false)

            var stateDirtyA = await rig.pedal.state
            stateDirtyA.presetIndex = 1
            stateDirtyA.dirty = true
            let freshDirtyOriginA = StateEncoder.dump(stateDirtyA, withLists: false)

            // Part A: preSwitchSafetyCheck receives [staleCleanPresetB, freshDirtyOriginA]
            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            await rig.pedal.setHooks(FakePedal.Hooks())

            s.monitor.written.removeAll()
            rig.gate.forget()
            rig.gate.hold(67)
            let taskA = Task { await s.runMutedBackup() }
            try await rig.until("mute ON hit gate") { rig.gate.arrived(67) >= 1 }
            await rig.pedal.setHooks(dropHooks)
            rig.gate.forget()
            rig.gate.open(67)

            try await rig.until("preSwitch call 1 sent") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.notify(type: 2, body: staleCleanPresetB)
            try await rig.until("preSwitch call 2 sent") { rig.gate.arrived(1) >= 2 }
            await rig.pedal.notify(type: 2, body: freshDirtyOriginA)

            let resA = await taskA.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resA.ok, "Conflicting replies MUST fail closed!")
            XCTAssertFalse(resA.switchedAny)
            let loadedA = await rig.pedal.loadedPresets
            XCTAssertTrue(loadedA.isEmpty)
            let offWritesA = s.monitor.written.filter { $0 == "outputs=0" }
            XCTAssertTrue(offWritesA.isEmpty, "ZERO Mute OFF writes allowed on conflicting replies! Got: \(s.monitor.written)")
            XCTAssertTrue(s.dirty, "Dirty protection MUST be retained when conflicting replies include a dirty origin!")
            XCTAssertTrue(s.dirtyForPrompt, "Subsequent switches MUST still require the unsaved-edits prompt!")
            XCTAssertEqual(s.presetIndex, 1, "Stale clean preset B MUST NOT overwrite origin A in store!")
            let markerA = try rig.library.interruptedBackup()
            XCTAssertNotNil(markerA, "Recovery marker MUST be retained!")
        }

        // Part B (fresh StoreRig so statesAsked starts at 0): setAndConfirmMuteOutput receives [staleCleanPresetB, freshDirtyOriginA]
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = true; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()

            var stateCleanB = await rig.pedal.state
            stateCleanB.presetIndex = 0
            stateCleanB.dirty = false
            let staleCleanPresetB = StateEncoder.dump(stateCleanB, withLists: false)

            var stateDirtyA = await rig.pedal.state
            stateDirtyA.presetIndex = 1
            stateDirtyA.dirty = true
            let freshDirtyOriginA = StateEncoder.dump(stateDirtyA, withLists: false)

            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            let writesBeforeB = await rig.sent()
            rig.gate.forget()
            let offTaskB = Task {
                await s.setAndConfirmMuteOutput(false, timeout: 2.0, retries: 1, expectedPresetForUnmute: 2, allowDirtyForUnmute: false)
            }
            try await rig.until("Mute OFF reval call 1 sent") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.notify(type: 2, body: staleCleanPresetB)
            try await rig.until("Mute OFF reval call 2 sent") { rig.gate.arrived(1) >= 2 }
            await rig.pedal.notify(type: 2, body: freshDirtyOriginA)

            let resB = await offTaskB.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resB.confirmed)
            let deliveredB = await rig.types(since: writesBeforeB)
            XCTAssertFalse(deliveredB.contains(67), "ZERO type-67 OFF write allowed on conflicting replies! Got: \(deliveredB)")
            XCTAssertTrue(s.dirty, "Dirty protection MUST be retained after conflicting replies in Mute OFF revalidation!")
            XCTAssertTrue(s.dirtyForPrompt)
            XCTAssertEqual(s.presetIndex, 1, "Stale clean preset B MUST NOT overwrite origin A in store!")
        }
    }

    /// Round-6 P1 (2): Mixed clean/dirty replies on the origin preset MUST be rejected BEFORE checking `allowDirtyForUnmute`
    /// (zero OFF write, dirty protection retained), while unanimous dirty replies with `allowDirtyForUnmute == true` still succeed!
    func testR6_P1_2_MixedCleanAndDirtyOriginRepliesRejectedEvenWithAllowDirtyForUnmute() async throws {
        // Part A: Mixed clean + dirty replies with allowDirtyForUnmute == true -> MUST reject with ZERO OFF write!
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = true; $0.dirty = false }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()

            var stateClean = await rig.pedal.state
            stateClean.presetIndex = 1
            stateClean.dirty = false
            let cleanOriginBody = StateEncoder.dump(stateClean, withLists: false)

            var stateDirty = await rig.pedal.state
            stateDirty.presetIndex = 1
            stateDirty.dirty = true
            let dirtyOriginBody = StateEncoder.dump(stateDirty, withLists: false)

            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            let writesBeforeA = await rig.sent()
            rig.gate.forget()
            let offTaskA = Task {
                await s.setAndConfirmMuteOutput(false, timeout: 2.0, retries: 1, expectedPresetForUnmute: 2, allowDirtyForUnmute: true)
            }
            try await rig.until("mixed dirty call 1 sent") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.notify(type: 2, body: cleanOriginBody)
            try await rig.until("mixed dirty call 2 sent") { rig.gate.arrived(1) >= 2 }
            await rig.pedal.notify(type: 2, body: dirtyOriginBody)

            let resA = await offTaskA.value
            await rig.pedal.setHooks(FakePedal.Hooks())
            XCTAssertFalse(resA.confirmed, "Mixed clean/dirty replies MUST be rejected even when allowDirtyForUnmute is true!")
            let deliveredA = await rig.types(since: writesBeforeA)
            XCTAssertFalse(deliveredA.contains(67), "ZERO type-67 OFF write allowed on mixed clean/dirty replies! Got: \(deliveredA)")
            let muteA = await rig.pedal.state.muteOutputs
            XCTAssertTrue(muteA, "Pedal MUST remain safely muted ON!")
            XCTAssertTrue(s.dirty, "Dirty protection MUST be retained on mixed clean/dirty replies!")
        }

        // Part B (fresh StoreRig): Unanimous dirty replies with allowDirtyForUnmute == true -> preserves no-switch dirty cleanup!
        try await StoreRig.with { rig in
            let s = rig.store
            try await self.prepareSmallPedal(rig)
            await rig.pedal.mutate { $0.presetIndex = 1; $0.muteOutputs = true; $0.dirty = true }
            _ = await s.refreshState()
            await s.readMonitoring()
            try await rig.settled()

            let dirtyOriginBody = await StateEncoder.dump(rig.pedal.state, withLists: false)

            var dropHooks = FakePedal.Hooks()
            dropHooks.dropStateReads = true
            await rig.pedal.setHooks(dropHooks)
            _ = try? await s.session?.requestState(timeout: 0.12)
            rig.gate.forget()
            let offTaskB = Task {
                await s.setAndConfirmMuteOutput(false, timeout: 2.0, retries: 1, expectedPresetForUnmute: 2, allowDirtyForUnmute: true)
            }
            try await rig.until("unanimous dirty call 1 sent") { rig.gate.arrived(1) >= 1 }
            await rig.pedal.notify(type: 2, body: dirtyOriginBody)
            try await rig.until("unanimous dirty call 2 sent") { rig.gate.arrived(1) >= 2 }
            await rig.pedal.setHooks(FakePedal.Hooks())
            await rig.pedal.notify(type: 2, body: dirtyOriginBody)

            let resB = await offTaskB.value
            XCTAssertTrue(resB.confirmed, "Unanimous dirty replies with allowDirtyForUnmute == true MUST still restore Mute OFF!")
            let muteB = await rig.pedal.state.muteOutputs
            XCTAssertFalse(muteB, "Mute Guitar Output should be restored OFF on unanimous dirty origin!")
        }
    }
}
