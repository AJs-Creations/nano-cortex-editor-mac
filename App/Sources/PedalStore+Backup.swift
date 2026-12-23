// Phase B: Muted 64-preset backup runner, fresh post-write Mute Guitar Output confirmation,
// origin preset restore, and interrupted-backup / lingering-Mute recovery banner integration.

import Foundation
import Observation
import NanoCore

/// Thread-safe cancel flag shared between `@MainActor` UI and off-main `BackupRunner`.
final class BackupCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func set(_ value: Bool) { lock.withLock { cancelled = value } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

@MainActor @Observable
final class BackupState {
    var running = false
    var cancelRequested = false
    var phase: BackupPhase = .idle
    var progress: BackupProgress? = nil
    var preflightOpen = false
    var preflightInfo: BackupPreflightResult? = nil
    var blockedMessage: String? = nil
    var result: BackupRunResult? = nil
    var interruptedMarker: BackupInterruptedMarker? = nil
    var restoringMute = false

    @ObservationIgnored let cancelFlag = BackupCancelFlag()
    @ObservationIgnored var libraryStore: LibraryStore
    @ObservationIgnored var timing = BackupTiming()
    /// Test hook: throw a simulated storage error on the N-th `saveBackup` call that writes backup bytes.
    @ObservationIgnored var failCheckpointOnBackupSaveCall: Int? = nil
    @ObservationIgnored var backupSaveCallCount = 0

    init(libraryStore: LibraryStore = LibraryStore()) {
        self.libraryStore = libraryStore
    }
}

extension PedalStore {
    // MARK: - Recovery banner helpers

    /// True ONLY when connected, device settings are read, no backup is running, and the recovery marker
    /// records a KNOWN `Bool` `originalMuteOutput`. When unknown (`nil`), the button is disabled AND guarded.
    var canRestoreInterruptedMute: Bool {
        connected
            && deviceSettings != nil
            && !backup.running
            && !restore.running
            && !restore.restoringMute
            && !backup.restoringMute
            && backup.interruptedMarker?.originalMuteOutput != nil
    }

    func refreshBackupRecoveryBanner() {
        if let marker = try? backup.libraryStore.interruptedBackup() {
            backup.interruptedMarker = marker
        } else {
            backup.interruptedMarker = nil
        }
    }

    /// Explicitly restores Mute Guitar Output to the recorded `originalMuteOutput` after an interrupted backup.
    /// NEVER sends any mute write when `originalMuteOutput` is `nil` (unknown), and ONLY clears the recovery
    /// marker when a fresh post-write type-66 readback confirms exact field 16 === (want ? 1 : 0).
    @discardableResult
    func restoreInterruptedBackupMute() async -> Bool {
        guard let marker = backup.interruptedMarker,
              let wantMute = marker.originalMuteOutput,
              connected,
              deviceSettings != nil,
              !backup.running,
              !restore.running,
              !restore.restoringMute,
              !backup.restoringMute else {
            return false
        }
        backup.restoringMute = true
        defer { backup.restoringMute = false }

        let res = await setAndConfirmMuteOutput(
            wantMute,
            timeout: backup.timing.muteTimeoutSeconds,
            retries: 1
        )
        guard res.confirmed, BackupPlan.isFreshExactMute(res, wantOn: wantMute) else {
            toast("Could not confirm Mute Guitar Output \(wantMute ? "ON" : "OFF"). Check Settings → Device.")
            refreshBackupRecoveryBanner()
            return false
        }
        try? backup.libraryStore.clearInterruptedBackup(backupId: marker.backupId, muteRestored: true)
        refreshBackupRecoveryBanner()
        toast("Mute Guitar Output restored to \(wantMute ? "ON" : "OFF").")
        return true
    }

    func dismissInterruptedBackupBanner() {
        if let marker = backup.interruptedMarker {
            try? backup.libraryStore.clearInterruptedBackup(backupId: marker.backupId, dismissed: true)
        }
        refreshBackupRecoveryBanner()
    }

    // MARK: - Pre-flight & UI entry point

    var backupBusyReason: String? {
        if backup.running { return "A pedal backup is already in progress." }
        if restore.running { return "A pedal restore is in progress. Wait for it to finish." }
        if restore.restoringMute || backup.restoringMute { return "Wait for Mute Guitar Output restoration to finish." }
        if importingPreset { return "A preset import is already running. Wait for it to finish." }
        if saving || uploading || scanning != nil || reorder.moving || auditions.capture.busy || auditions.ir.busy {
            return "Wait for the current pedal operation to finish before starting a backup."
        }
        if auditioning {
            return "Stop the active preview / audition before starting a backup."
        }
        if live.edits.waiting {
            return "An edit is still on its way to the pedal. Try again in a moment."
        }
        return nil
    }

    func buildBackupPreflightInput(ignoreBackupRunning: Bool = false) -> BackupPreflightInput {
        let busy: String? = ignoreBackupRunning ? nil : backupBusyReason
        let listReady = firstReadRefusal == nil
            && positionsRefusal == nil
            && !reorder.knowledge.unknown
            && metadata != nil
            && state != nil
            && !loads.loading
        let listReason = firstReadRefusal ?? positionsRefusal
            ?? (reorder.knowledge.unknown ? PresetKnowledge.message : nil)
            ?? (loads.loading ? "The preset is still loading. Try again in a moment." : nil)

        // Never trust optimistic/pending or non-0/1 Mute Guitar Output!
        let muteOutput: Bool?
        if !monitor.pending.contains(.outputs),
           deviceSettings != nil,
           let raw = monitor.reportedOutputsRaw {
            muteOutput = raw == 1 ? true : (raw == 0 ? false : nil)
        } else {
            muteOutput = nil
        }

        let empty1Based = Set((metadata?.emptyPresets ?? []).map { $0 + 1 })
        let origin1Based = state.map { $0.presetIndex + 1 } ?? 0
        // P1 (5): Check disk & memory for any unresolved recovery marker before permitting a new backup!
        let unresolvedId = (try? backup.libraryStore.interruptedBackup())?.backupId ?? backup.interruptedMarker?.backupId
        return BackupPreflightInput(
            connected: connected,
            busyReason: busy,
            listReady: listReady,
            listUnknownReason: listReason,
            dirty: dirtyForPrompt,
            muteOutput: muteOutput,
            originPreset: origin1Based,
            emptyPresets: empty1Based,
            unresolvedRecoveryBackupId: unresolvedId
        )
    }

    /// Entry point for File → Back Up Pedal… (`⇧⌘B`) and Pedal → Back Up Pedal….
    /// Runs pre-flight first; if blocked, shows why; otherwise opens the mandatory pre-flight confirmation sheet
    /// containing the explicit firmware cab-relink warning.
    @discardableResult
    func requestBackupPedal() -> BackupPreflightResult {
        let pf = BackupPlan.checkPreflight(buildBackupPreflightInput())
        if !pf.ok {
            backup.preflightInfo = nil
            backup.preflightOpen = false
            backup.blockedMessage = pf.message ?? "Cannot start backup right now."
            return pf
        }
        backup.blockedMessage = nil
        backup.preflightInfo = pf
        backup.preflightOpen = true
        return pf
    }

    /// Called when the user clicks "Start Muted Backup" in the pre-flight sheet.
    func confirmAndStartBackup() {
        backup.preflightOpen = false
        backup.preflightInfo = nil
        Task { _ = await runMutedBackup(presentResultSheet: true) }
    }

    func cancelBackup() {
        guard backup.running else { return }
        backup.cancelRequested = true
        backup.cancelFlag.set(true)
    }

    // MARK: - Fresh post-write Mute Guitar Output verification

    /// Requests a fresh type-65 -> type-66 readback and returns the exact raw field-16 value (0 or 1; rejects nonzero != 1).
    /// Strictly accepts ONLY a type-66 reply arriving AFTER the type-65 write completes.
    func readFreshMuteOutput(timeout: TimeInterval = 3.0, retries: Int = 1) async -> BackupMuteReadResult {
        guard let activeSession = session, connected else {
            return BackupMuteReadResult(
                ok: false,
                fresh: false,
                confirmed: false,
                error: "Connection lost while reading Mute Guitar Output."
            )
        }
        for _ in 0...max(0, retries) {
            guard connected, session === activeSession else {
                return BackupMuteReadResult(
                    ok: false,
                    fresh: false,
                    confirmed: false,
                    error: "Connection lost while reading Mute Guitar Output."
                )
            }
            do {
                let s = try await activeSession.readFreshDeviceSettings(timeout: timeout)
                guard connected, session === activeSession else {
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: "Connection lost while reading Mute Guitar Output."
                    )
                }
                deviceSettings = s
                applyMonitoringReport(s)
                let raw = s.muteOutputsRaw
                let boolVal: Bool? = raw == 1 ? true : (raw == 0 ? false : nil)
                return BackupMuteReadResult(
                    ok: true,
                    fresh: true,
                    confirmed: boolVal != nil,
                    reportedRaw: raw,
                    reportedBool: boolVal
                )
            } catch {
                append("Fresh Mute Guitar Output read failed: \(error)")
            }
        }
        return BackupMuteReadResult(
            ok: false,
            fresh: false,
            confirmed: false,
            error: "Could not read a fresh Mute Guitar Output confirmation from the pedal."
        )
    }

    /// Writes Mute Guitar Output (type 67 field 13 = 0|1), waits for write completion (type 68),
    /// then sends a FRESH post-write type-65 request and confirms exact type-66 field 16 === (want ? 1 : 0)
    /// arriving STRICTLY AFTER that post-write request.
    /// Invalidates prior attempt's readback BEFORE EVERY retry so a dropped retry reply can NEVER fall back
    /// to attempt 1's OFF readback and can NEVER clear the recovery marker.
    func setAndConfirmMuteOutput(
        _ want: Bool,
        timeout: TimeInterval = 3.0,
        retries: Int = 1,
        expectedPresetForUnmute: Int? = nil,
        allowDirtyForUnmute: Bool = false,
        guardBeforeWrite: (@Sendable () async -> String?)? = nil
    ) async -> BackupMuteReadResult {
        let wantRaw: UInt64 = want ? 1 : 0
        guard let activeSession = session, connected, deviceSettings != nil else {
            return BackupMuteReadResult(
                ok: false,
                fresh: false,
                confirmed: false,
                error: "Connection lost while setting Mute Guitar Output."
            )
        }

        monitor.muteConfirmActive = true
        defer { monitor.muteConfirmActive = false }

        return await monitor.gate.run {
            defer { monitor.pending.remove(.outputs) }
            var lastFreshReply = false
            var lastFreshRaw: UInt64? = nil
            var lastFreshBool: Bool? = nil

            for _ in 0...max(0, retries) {
                // CRITICAL: Invalidate any readback from a previous attempt before sending a new write!
                lastFreshReply = false
                lastFreshRaw = nil
                lastFreshBool = nil

                guard connected, session === activeSession, deviceSettings != nil else {
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: "Connection lost while setting Mute Guitar Output."
                    )
                }

                // Dynamic pre-write guard checked on EVERY attempt AND retry (e.g., `.index.lock` journal identity check or cancel/dirty guard)!
                if let guardBeforeWrite, let guardErr = await guardBeforeWrite() {
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: guardErr
                    )
                }

                // Round-3 & Round-4 P0 (1)+(2): Before EVERY automatic Mute OFF write (attempt 0 AND retries!),
                // use `stateFromNow` so delayed type-2 replies from timed-out earlier requests are drained/rejected,
                // and bind the verified `presetGeneration` to `writeMonitoring` so a reported footswitch change
                // cancels a queued/held OFF write BEFORE transmission!
                var verifiedGeneration: UInt64? = nil
                if !want, let expectedPreset = expectedPresetForUnmute {
                    guard !loads.loading else {
                        return BackupMuteReadResult(
                            ok: false,
                            fresh: false,
                            confirmed: false,
                            error: "A preset change is in progress on the pedal before restoring Mute OFF; kept Mute ON for safety."
                        )
                    }
                    let genBefore = await activeSession.currentPresetGeneration
                    do {
                        let replies = try await activeSession.statesFromNow(timeout: timeout)
                        let genAfter = await activeSession.currentPresetGeneration
                        guard connected, session === activeSession, !loads.loading, genAfter == genBefore else {
                            return BackupMuteReadResult(
                                ok: false,
                                fresh: false,
                                confirmed: false,
                                error: "Pedal state changed while verifying origin preset before restoring Mute OFF; kept Mute ON for safety."
                            )
                        }
                        // Round-5 & Round-6 P1 (1)+(2): Check unanimity across ALL observed replies FIRST!
                        // - If replies conflict on preset OR dirty flag, NEVER apply a conflicting reply (which could
                        //   overwrite dirty protection), retain dirty if any reply was dirty, and fail closed BEFORE
                        //   checking `allowDirtyForUnmute`!
                        let anyDirty = replies.contains(where: \.dirty)
                        let presetIndices = Set(replies.map(\.presetIndex))
                        let dirtyFlags = Set(replies.map(\.dirty))
                        if presetIndices.count > 1 || dirtyFlags.count > 1 {
                            if anyDirty { dirty = true }
                            return BackupMuteReadResult(
                                ok: false,
                                fresh: false,
                                confirmed: false,
                                error: "Conflicting state replies arrived while verifying origin preset before restoring Mute OFF; kept Mute ON for safety."
                            )
                        }
                        guard let agreed = replies.first else {
                            return BackupMuteReadResult(
                                ok: false,
                                fresh: false,
                                confirmed: false,
                                error: "Could not confirm active preset state before restoring Mute OFF; kept Mute ON for safety."
                            )
                        }
                        if agreed.presetIndex + 1 != expectedPreset {
                            let preserveDirty = dirtyForPrompt || agreed.dirty
                            _ = await applyState(agreed, presetLoad: false, reload: false)
                            if preserveDirty { dirty = true }
                            return BackupMuteReadResult(
                                ok: false,
                                fresh: false,
                                confirmed: false,
                                error: "Active preset changed to Preset \(agreed.presetIndex + 1) (expected Preset \(expectedPreset)) before restoring Mute OFF; kept Mute ON for safety."
                            )
                        }
                        if !allowDirtyForUnmute && (agreed.dirty || dirtyForPrompt) {
                            dirty = true
                            return BackupMuteReadResult(
                                ok: false,
                                fresh: false,
                                confirmed: false,
                                error: "Unsaved edits appeared on the pedal before restoring Mute OFF; kept Mute ON for safety."
                            )
                        }
                        verifiedGeneration = genAfter
                    } catch {
                        return BackupMuteReadResult(
                            ok: false,
                            fresh: false,
                            confirmed: false,
                            error: "Could not confirm active preset state before restoring Mute OFF (\(error)); kept Mute ON for safety."
                        )
                    }
                }

                // Re-check dynamic guard immediately before sending the type-67 frame!
                if let guardBeforeWrite, let guardErr = await guardBeforeWrite() {
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: guardErr
                    )
                }

                // 1. Write type 67 field 13 = (want ? 1 : 0) and wait for write completion / type 68 ack.
                monitor.pending.insert(.outputs)
                monitor.written.append("\(Monitor.outputs.rawValue)=\(want ? 1 : 0)")
                let writeAcked: Bool
                do {
                    writeAcked = try await activeSession.writeMonitoring(
                        .outputs,
                        on: want,
                        timeout: timeout,
                        expectedGeneration: verifiedGeneration
                    )
                } catch TransportError.presetChanged {
                    append("Backup Mute Guitar Output OFF cancelled before transmission: preset changed on pedal")
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: "Active preset changed on the pedal before Mute Guitar Output OFF could be sent; cancelled OFF write and kept Mute ON for safety."
                    )
                } catch {
                    append("Backup Mute Guitar Output write failed: \(error)")
                    guard connected, session === activeSession else {
                        return BackupMuteReadResult(
                            ok: false,
                            fresh: false,
                            confirmed: false,
                            error: "Connection lost while setting Mute Guitar Output."
                        )
                    }
                    continue
                }

                guard connected, session === activeSession else {
                    return BackupMuteReadResult(
                        ok: false,
                        fresh: false,
                        confirmed: false,
                        error: "Connection lost while confirming Mute Guitar Output."
                    )
                }
                if !writeAcked {
                    append("Backup Mute Guitar Output write REFUSED by pedal (want=\(want ? 1 : 0))")
                }

                // 2. Send a FRESH post-write type-65 request strictly AFTER write completion.
                //    `readFreshDeviceSettings` ignores any delayed pre-write type-66 arriving before type 65 completes.
                do {
                    let s = try await activeSession.readFreshDeviceSettings(timeout: timeout)
                    guard connected, session === activeSession else {
                        return BackupMuteReadResult(
                            ok: false,
                            fresh: false,
                            confirmed: false,
                            error: "Connection lost while confirming Mute Guitar Output."
                        )
                    }
                    deviceSettings = s
                    applyMonitoringReport(s)
                    let raw = s.muteOutputsRaw
                    let boolVal: Bool? = raw == 1 ? true : (raw == 0 ? false : nil)
                    lastFreshReply = true
                    lastFreshRaw = raw
                    lastFreshBool = boolVal

                    if raw == wantRaw {
                        monitor.pending.remove(.outputs)
                        monitor.outputs = want
                        return BackupMuteReadResult(
                            ok: true,
                            fresh: true,
                            confirmed: true,
                            reportedRaw: raw,
                            reportedBool: want
                        )
                    }

                    // Follow-up fresh read in case pedal had not yet reflected the write on the first type 66.
                    if let s2 = try? await activeSession.readFreshDeviceSettings(timeout: min(0.8, timeout)),
                       connected, session === activeSession {
                        deviceSettings = s2
                        applyMonitoringReport(s2)
                        let raw2 = s2.muteOutputsRaw
                        let boolVal2: Bool? = raw2 == 1 ? true : (raw2 == 0 ? false : nil)
                        lastFreshReply = true
                        lastFreshRaw = raw2
                        lastFreshBool = boolVal2
                        if raw2 == wantRaw {
                            monitor.pending.remove(.outputs)
                            monitor.outputs = want
                            return BackupMuteReadResult(
                                ok: true,
                                fresh: true,
                                confirmed: true,
                                reportedRaw: raw2,
                                reportedBool: want
                            )
                        }
                    }
                } catch {
                    append("Backup Mute Guitar Output read-back failed: \(error)")
                    guard connected, session === activeSession else {
                        return BackupMuteReadResult(
                            ok: false,
                            fresh: false,
                            confirmed: false,
                            error: "Connection lost while confirming Mute Guitar Output."
                        )
                    }
                }
            }

            monitor.pending.remove(.outputs)
            if let b = lastFreshBool {
                monitor.outputs = b
            }
            return BackupMuteReadResult(
                ok: false,
                fresh: lastFreshReply,
                confirmed: false,
                reportedRaw: lastFreshReply ? lastFreshRaw : nil,
                reportedBool: lastFreshReply ? lastFreshBool : nil,
                error: "Could not confirm Mute Guitar Output \(want ? "ON" : "OFF") (type 66 field 16 === \(wantRaw)) from the pedal."
            )
        }
    }

    // MARK: - Main backup runner

    /// Executes the full Phase B muted 64-preset backup state machine on the connected session.
    @discardableResult
    func runMutedBackup(presentResultSheet: Bool = false) async -> BackupRunResult {
        // Re-check preflight synchronously before claiming ownership.
        let pf = BackupPlan.checkPreflight(buildBackupPreflightInput())
        if !pf.ok {
            let err = pf.message ?? "Cannot start backup right now."
            if presentResultSheet { backup.blockedMessage = err }
            return BackupRunResult(
                ok: false,
                phase: .failed,
                code: pf.code?.rawValue ?? "preflight_failed",
                error: err,
                switchedAny: false
            )
        }
        guard let activeSession = session else {
            let err = "Connect your Nano Cortex before backing up."
            if presentResultSheet { backup.blockedMessage = err }
            return BackupRunResult(ok: false, phase: .failed, code: "disconnected", error: err, switchedAny: false)
        }

        backup.running = true
        backup.cancelRequested = false
        backup.cancelFlag.set(false)
        backup.phase = .precheck
        backup.progress = BackupProgress(phase: .precheck, done: 0, total: pf.usedCount, message: "Preparing backup…")
        backup.result = nil
        backup.backupSaveCallCount = 0
        lastAction = "Backing up pedal…"

        let cancelFlag = backup.cancelFlag
        let env = StoreBackupEnvironment(store: self, session: activeSession)
        let result = await BackupRunner.run(
            env: env,
            checker: .shared,
            timing: backup.timing,
            isCancelRequested: { cancelFlag.isCancelled },
            onState: { [weak self] phase in
                await MainActor.run {
                    self?.backup.phase = phase
                }
            },
            onProgress: { [weak self] prog in
                await MainActor.run {
                    self?.backup.progress = prog
                    if !prog.message.isEmpty { self?.lastAction = prog.message }
                }
            }
        )

        backup.running = false
        backup.cancelRequested = false
        backup.cancelFlag.set(false)
        backup.phase = result.phase
        backup.progress = nil
        lastAction = ""
        refreshBackupRecoveryBanner()

        let summary = "Pedal backup finished (\(result.phase.rawValue))"
            + (result.backupId.map { " in backups/\($0)" } ?? "")
            + " [ok=\(result.counts.ok), empty=\(result.counts.empty), partial=\(result.counts.partial), failed=\(result.counts.failed)]"
        append(summary)

        Task { await localLibrary.refreshAll(keepSelection: true) }   // whichever tab is open; also one that stopped halfway

        if presentResultSheet {
            backup.result = result
        }
        return result
    }

    // MARK: - Per-preset settling & backup serialization helpers

    fileprivate func settlePresetForBackup(
        _ number: Int,
        session activeSession: Session,
        timeout: TimeInterval
    ) async -> BackupPresetReadResult {
        let index = number - 1
        guard connected, session === activeSession, state?.presetIndex == index else {
            return BackupPresetReadResult(ok: false, error: "Preset \(number) is not active.")
        }
        let shortTimeout = min(3.0, timeout)

        // 1. Cab tone params if cab is on & slot-based (never for bypassed / library cabs)
        if cab.on && !cab.fromLibrary && cab.slot > 0 && !cab.loaded {
            for _ in 0..<2 {
                guard connected, session === activeSession, state?.presetIndex == index else {
                    return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
                }
                if cab.loaded { break }
                askForCab(again: 0)
                let deadline = Date().addingTimeInterval(shortTimeout)
                while Date() < deadline, connected, session === activeSession, state?.presetIndex == index, !cab.loaded {
                    try? await Task.sleep(for: .milliseconds(15))
                }
                if cab.loaded { break }
            }
        }
        guard connected, session === activeSession, state?.presetIndex == index else {
            return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
        }

        // 2. Switched-ON known FX params ONLY (NEVER send type-137 reads for bypassed FX!)
        func missingActiveSlots() -> [Slot] {
            Slot.allCases.filter { slot in
                guard let b = blocks[slot], b.on, b.unknownId == nil, let m = b.model, !m.params.isEmpty else {
                    return false
                }
                return !b.valuesKnown(preset: index)
            }
        }
        if !missingActiveSlots().isEmpty && !effectReadsStopped {
            let deadline1 = Date().addingTimeInterval(shortTimeout)
            while Date() < deadline1, connected, session === activeSession, state?.presetIndex == index, !missingActiveSlots().isEmpty {
                try? await Task.sleep(for: .milliseconds(15))
            }
            let stillMissing = missingActiveSlots()
            if !stillMissing.isEmpty, connected, session === activeSession, state?.presetIndex == index, !effectReadsStopped {
                await activeSession.readFXParams(stillMissing, replacing: false, asked: live.edits.asked())
                let deadline2 = Date().addingTimeInterval(shortTimeout)
                while Date() < deadline2, connected, session === activeSession, state?.presetIndex == index, !missingActiveSlots().isEmpty {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        }
        guard connected, session === activeSession, state?.presetIndex == index else {
            return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
        }

        // 3. Expression assignments (type 60 -> 61, 1 retry)
        if expressionPreset != index || expression == nil {
            for _ in 0..<2 {
                guard connected, session === activeSession, state?.presetIndex == index else {
                    return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
                }
                if let exp = try? await activeSession.readExpression(index: index) {
                    guard connected, session === activeSession, state?.presetIndex == index else {
                        return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
                    }
                    expression = exp
                    expressionPreset = index
                    expressionError = nil
                    break
                }
            }
        }
        guard connected, session === activeSession, state?.presetIndex == index else {
            return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
        }
        return BackupPresetReadResult(ok: true)
    }

    fileprivate func serializePresetForBackup(_ number: Int) -> BackupSerializedPreset {
        let index = number - 1
        guard let st = state, st.presetIndex == index else {
            return BackupSerializedPreset(ok: false, error: "Preset \(number) state is not available.")
        }
        let name = storedName(index).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "Preset \(number)"
        let cabSnap = PresetExportSnapshot.CabSnapshot(
            on: cab.on,
            slot: cab.slot,
            fromLibrary: cab.fromLibrary,
            name: cab.name,
            mic: cab.mic,
            position: cab.position,
            levelDb: cab.levelDb,
            highPassHz: cab.highPassHz,
            lowPassHz: cab.lowPassHz,
            toneKnown: cab.loaded
        )
        let exp: ExpressionAssignments? = (expressionPreset == index) ? expression : nil
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.1"

        let snapshot = PresetExportSnapshot(
            presetName: name,
            state: st,
            blocks: blocks,
            cab: cabSnap,
            tempo: presetTempo ?? st.tempo,
            expression: exp,
            library: library,
            captureCloudId: nil,
            captureAuthor: nil,
            appVersion: appVersion,
            exportedAt: Date(),
            includeRaw: true,
            backupMode: true
        )

        switch PresetExporter.export(snapshot) {
        case .failure(let err):
            return BackupSerializedPreset(ok: false, error: err.message)
        case .success(let output):
            guard let parsedDoc = try? JSONValue.parse(output.data),
                  let presetObj = parsedDoc["preset"] else {
                return BackupSerializedPreset(ok: false, error: "Could not decode serialized preset \(number).")
            }
            let unreadReasons = NanoPresetChecker.shared.unreadReasons(for: presetObj)
            let status: BackupPresetStatus = unreadReasons.isEmpty ? .ok : .partial

            var slotMic: (slot: Int, info: BackupCabMicInfo)? = nil
            if let cabObj = presetObj["cab"],
               cabObj["on"]?.boolValue == true,
               cabObj["source"]?.stringValue == "factory",
               let hint = cabObj["slotHint"]?.intValue, (1...5).contains(hint),
               let mic = cabObj["mic"]?.stringValue, !mic.isEmpty,
               let pos = cabObj["position"]?.intValue, (1...6).contains(pos) {
                slotMic = (hint, BackupCabMicInfo(mic: mic, position: pos))
            }

            return BackupSerializedPreset(
                ok: true,
                presetJSON: presetObj,
                status: status,
                bypassedUnreadSlots: output.bypassedUnreadSlots.map(\.rawValue),
                cabSlotMic: slotMic
            )
        }
    }
}

// MARK: - BackupEnvironment adapter onto PedalStore

private final class StoreBackupEnvironment: BackupEnvironment, @unchecked Sendable {
    private weak var store: PedalStore?
    private let session: Session

    init(store: PedalStore, session: Session) {
        self.store = store
        self.session = session
    }

    func preflightInput() async -> BackupPreflightInput {
        await MainActor.run {
            guard let store else {
                return BackupPreflightInput(connected: false, listReady: false, dirty: false, muteOutput: nil, originPreset: 0, emptyPresets: [])
            }
            return store.buildBackupPreflightInput(ignoreBackupRunning: true)
        }
    }

    func isStillConnected() async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.connected && store.session === self.session
        }
    }

    func isListStillValid(token: Int) async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.connected
                && store.session === self.session
                && store.positions == .known
                && !store.reorder.knowledge.unknown
                && store.listNumber == token
        }
    }

    func isMuteConfirmedOn() async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.connected
                && store.session === self.session
                && !store.monitor.pending.contains(.outputs)
                && store.monitor.reportedOutputsRaw == 1
        }
    }

    func isDirty() async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.dirtyForPrompt || store.state?.dirty == true
        }
    }

    func preSwitchSafetyCheck(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
        await preSwitchCheckOnMain(expectedOrigin: expectedOrigin, timeout: timeout)
    }

    @MainActor
    private func preSwitchCheckOnMain(expectedOrigin: Int, timeout: TimeInterval) async -> BackupPreSwitchCheckResult {
        guard let store, store.connected, store.session === session else {
            return BackupPreSwitchCheckResult(ok: false, code: "disconnected", error: "Pedal disconnected before switching presets.")
        }
        if store.loads.loading {
            return BackupPreSwitchCheckResult(
                ok: false,
                code: "origin_changed",
                error: "A preset change is in progress on the pedal before switching presets. Nothing was switched."
            )
        }
        if store.dirtyForPrompt || store.state?.dirty == true {
            return BackupPreSwitchCheckResult(
                ok: false,
                code: "dirty",
                error: "Unsaved edits appeared on the pedal before switching presets. Save or discard edits first; nothing was switched."
            )
        }
        if let cur = store.state?.presetIndex, cur + 1 != expectedOrigin {
            return BackupPreSwitchCheckResult(
                ok: false,
                code: "origin_changed",
                error: "The active preset changed on the pedal (now Preset \(cur + 1), expected Preset \(expectedOrigin)) before switching presets. Nothing was switched."
            )
        }
        // Perform a fresh post-call state check (`stateFromNow`) right before the first destructive switch
        // so delayed type-2 replies from timed-out earlier requests cannot spoof the origin preset!
        let genBefore = await session.currentPresetGeneration
        do {
            let replies = try await session.statesFromNow(timeout: timeout)
            let genAfter = await session.currentPresetGeneration
            guard store.connected, store.session === session else {
                return BackupPreSwitchCheckResult(ok: false, code: "disconnected", error: "Pedal disconnected before switching presets.")
            }
            if store.loads.loading || genAfter != genBefore {
                return BackupPreSwitchCheckResult(
                    ok: false,
                    code: "origin_changed",
                    error: "A preset change occurred on the pedal before switching presets. Nothing was switched."
                )
            }
            // Round-5 & Round-6 P1 (1): Check unanimity across ALL observed replies FIRST!
            // Never apply a conflicting reply (which could clear dirty protection); retain dirty on conflict and fail closed!
            let anyDirty = replies.contains(where: \.dirty)
            let presetIndices = Set(replies.map(\.presetIndex))
            let dirtyFlags = Set(replies.map(\.dirty))
            if presetIndices.count > 1 || dirtyFlags.count > 1 {
                if anyDirty { store.dirty = true }
                return BackupPreSwitchCheckResult(
                    ok: false,
                    code: "state_unconfirmed",
                    error: "Conflicting state replies arrived from the pedal before switching presets. Nothing was switched."
                )
            }
            guard let agreed = replies.first else {
                return BackupPreSwitchCheckResult(
                    ok: false,
                    code: "state_unconfirmed",
                    error: "Could not confirm clean origin preset before switching. Nothing was switched."
                )
            }
            if agreed.presetIndex + 1 != expectedOrigin {
                let preserveDirty = store.dirtyForPrompt || agreed.dirty
                _ = await store.applyState(agreed, presetLoad: false, reload: false)
                if preserveDirty { store.dirty = true }
                return BackupPreSwitchCheckResult(
                    ok: false,
                    code: "origin_changed",
                    error: "The active preset changed on the pedal (now Preset \(agreed.presetIndex + 1), expected Preset \(expectedOrigin)) before switching presets. Nothing was switched."
                )
            }
            if agreed.dirty || store.dirtyForPrompt {
                store.dirty = true
                return BackupPreSwitchCheckResult(
                    ok: false,
                    code: "dirty",
                    error: "Unsaved edits appeared on the pedal before switching presets. Save or discard edits first; nothing was switched."
                )
            }
            return BackupPreSwitchCheckResult(ok: true)
        } catch {
            return BackupPreSwitchCheckResult(
                ok: false,
                code: "state_unconfirmed",
                error: "Could not confirm clean origin preset before switching: \(error)"
            )
        }
    }

    func currentPresetNumber() async -> Int {
        await MainActor.run {
            guard let store, !store.loads.loading, let st = store.state else { return 0 }
            return st.presetIndex + 1
        }
    }

    func appVersion() async -> String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.1"
    }

    func stopAudition() async -> Bool {
        await MainActor.run {
            store
        } != nil ? await stopAuditionOnMain() : false
    }

    @MainActor
    private func stopAuditionOnMain() async -> Bool {
        guard let store else { return false }
        return await store.stopAnyAudition("backing up the pedal")
    }

    func readFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
        await MainActor.run { () -> Bool in
            guard let store else { return false }
            return store.connected && store.session === self.session
        } ? await performFreshListAndLibrary(timeout: timeout) : BackupListAndLibraryResult(ok: false, error: "Pedal disconnected.")
    }

    @MainActor
    private func performFreshListAndLibrary(timeout: TimeInterval) async -> BackupListAndLibraryResult {
        guard let store, store.connected, store.session === session else {
            return BackupListAndLibraryResult(ok: false, error: "Pedal disconnected.")
        }
        let freshMeta: Metadata
        let freshState: StateDump
        do {
            (freshMeta, freshState) = try await session.readAll()
        } catch {
            return BackupListAndLibraryResult(ok: false, error: "Could not read the 64-preset list from the pedal: \(error)")
        }
        guard store.connected, store.session === session else {
            return BackupListAndLibraryResult(ok: false, error: "Pedal disconnected while reading the preset list.")
        }
        if store.metadata != freshMeta { store.listNumber += 1 }
        store.metadata = freshMeta
        store.positions = .known
        let listToken = store.listNumber

        let freshLib: Library
        do {
            freshLib = try await session.requestLibrary()
        } catch {
            return BackupListAndLibraryResult(ok: false, error: "Could not read the pedal library: \(error)")
        }
        guard store.connected, store.session === session else {
            return BackupListAndLibraryResult(ok: false, error: "Pedal disconnected while reading the pedal library.")
        }
        store.library = freshLib

        // Classify empty slots strictly from authoritative `Metadata.emptyPresets` (the entry itself, NEVER the name "Empty").
        let empty1Based = Set(freshMeta.emptyPresets.map { $0 + 1 })
        var presetNames: [Int: String] = [:]
        for idx in 0..<min(64, freshMeta.presetNames.count) {
            presetNames[idx + 1] = freshMeta.presetNames[idx]
        }

        var fsDict: [String: Int?] = ["IA": nil, "IB": nil, "IIA": nil, "IIB": nil]
        if store.assignments != .unknown {
            let fs = freshState.footswitch
            for slot in FootswitchSlot.allCases {
                let v = fs[slot]
                fsDict[slot.label] = (0..<64).contains(v) ? (v + 1) : nil
            }
        }

        var capNames: [Int: String] = [:]
        for idx in 0..<min(25, freshMeta.captureNames.count) {
            capNames[idx + 1] = freshMeta.captureNames[idx]
        }
        var irNames: [Int: String] = [:]
        for idx in 0..<min(5, freshMeta.irNames.count) {
            irNames[idx + 1] = freshMeta.irNames[idx]
        }

        if freshState.dirty { store.dirty = true }
        let pedal = BackupPedalData(
            footswitches: fsDict,
            captureNames: capNames,
            irNames: irNames,
            library: freshLib
        )
        return BackupListAndLibraryResult(
            ok: true,
            presetCount: freshMeta.presetNames.count,
            captureSlotCount: freshMeta.captureNames.count,
            cabSlotCount: freshMeta.irNames.count,
            emptyPresets: empty1Based,
            presetNames: presetNames,
            pedal: pedal,
            firmware: freshState.firmware ?? store.state?.firmware,
            listToken: listToken,
            freshDirty: freshState.dirty || store.dirtyForPrompt,
            freshCurrentPreset: freshState.presetIndex + 1
        )
    }

    func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        await MainActor.run { store } != nil
            ? await readFreshMuteOnMain(timeout: timeout, retries: retries)
            : BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
    }

    @MainActor
    private func readFreshMuteOnMain(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        guard let store, store.connected, store.session === session else {
            return BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
        }
        return await store.readFreshMuteOutput(timeout: timeout, retries: retries)
    }

    func setAndConfirmMuteOutput(_ on: Bool, timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        await setAndConfirmMuteOutput(on, timeout: timeout, retries: retries, expectedPresetForUnmute: nil, allowDirtyForUnmute: false)
    }

    func setAndConfirmMuteOutput(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        allowDirtyForUnmute: Bool
    ) async -> BackupMuteReadResult {
        await MainActor.run { store } != nil
            ? await setAndConfirmMuteOnMain(
                on,
                timeout: timeout,
                retries: retries,
                expectedPresetForUnmute: expectedPresetForUnmute,
                allowDirtyForUnmute: allowDirtyForUnmute
            )
            : BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
    }

    @MainActor
    private func setAndConfirmMuteOnMain(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        allowDirtyForUnmute: Bool
    ) async -> BackupMuteReadResult {
        guard let store, store.connected, store.session === session else {
            return BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
        }
        return await store.setAndConfirmMuteOutput(
            on,
            timeout: timeout,
            retries: retries,
            expectedPresetForUnmute: expectedPresetForUnmute,
            allowDirtyForUnmute: allowDirtyForUnmute
        )
    }

    func loadAndSettlePreset(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
        await loadAndSettleOnMain(number, timeout: timeout, retries: retries, originRestore: originRestore)
    }

    @MainActor
    private func loadAndSettleOnMain(_ number: Int, timeout: TimeInterval, retries: Int, originRestore: Bool) async -> BackupPresetReadResult {
        guard let store else { return BackupPresetReadResult(ok: false, error: "Pedal disconnected.") }
        let index = number - 1
        var why: String?   // what the pedal said, if anything: then it did respond
        for attempt in 0...max(0, retries) {
            guard store.connected, store.session === session else {
                return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
            }
            // Round-2 P0 (1): Re-verify confirmed Mute ON AND !dirty immediately before EVERY type-29 switch (including retries!).
            guard !store.monitor.pending.contains(.outputs), store.monitor.reportedOutputsRaw == 1 else {
                return BackupPresetReadResult(
                    ok: false,
                    error: "Mute Guitar Output left confirmed ON before switching to Preset \(number); aborted switch."
                )
            }
            guard !store.dirtyForPrompt, store.state?.dirty != true else {
                return BackupPresetReadResult(
                    ok: false,
                    error: "Unsaved edits appeared on the pedal before switching to Preset \(number); aborted switch."
                )
            }
            // Round-3 P1 (2): Never send a scan switch after cancel, AND never retry originRestore after cancel!
            if (!originRestore || attempt > 0) && store.backup.cancelFlag.isCancelled {
                return BackupPresetReadResult(ok: false, error: "Backup cancelled.")
            }
            let load = store.loads.began(expecting: index)
            do {
                let st = try await session.selectPreset(index: index)
                guard store.connected, store.session === session else {
                    store.finishLoad(load)
                    return BackupPresetReadResult(ok: false, error: "Pedal disconnected.")
                }
                guard st.presetIndex == index else {
                    if st.dirty {
                        store.dirty = true
                        store.finishLoad(load)
                        return BackupPresetReadResult(ok: false, error: "The pedal stayed on preset \(st.presetIndex + 1), which has unsaved edits. They were left alone.", refused: true, unsavedEdits: true)
                    }
                    why = "The pedal stayed on preset \(st.presetIndex + 1) instead of loading preset \(number)."
                    store.finishLoad(load)
                    continue
                }
                why = nil
                let applied = await store.applyState(st, presetLoad: true)
                store.finishLoad(load)
                guard applied, store.connected, store.session === session, store.state?.presetIndex == index else {
                    continue
                }
                guard !store.monitor.pending.contains(.outputs), store.monitor.reportedOutputsRaw == 1 else {
                    return BackupPresetReadResult(
                        ok: false,
                        error: "Mute Guitar Output left confirmed ON while loading Preset \(number); stopped."
                    )
                }
                if originRestore {
                    return BackupPresetReadResult(ok: true)
                }
                let settled = await store.settlePresetForBackup(number, session: session, timeout: timeout)
                if settled.ok { return settled }
            } catch {
                store.append("Backup preset load \(number) failed: \(error)")
                if let no = error as? PresetRefused {
                    why = "\(no)"
                    if let edits = await store.unsavedAfterRefusal(no, session: session, timeout: timeout) {
                        store.finishLoad(load)
                        return BackupPresetReadResult(ok: false, error: "\(no) \(edits.reason)", refused: true, unsavedEdits: true)
                    }
                }
                store.finishLoad(load)
            }
        }
        return BackupPresetReadResult(ok: false, error: why ?? "Preset \(number) did not respond in time.", refused: why != nil)
    }

    func settleCurrentPreset(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
        await settleOnMain(number, timeout: timeout, retries: retries)
    }

    @MainActor
    private func settleOnMain(_ number: Int, timeout: TimeInterval, retries: Int) async -> BackupPresetReadResult {
        guard let store else { return BackupPresetReadResult(ok: false, error: "Pedal disconnected.") }
        for _ in 0...max(0, retries) {
            let res = await store.settlePresetForBackup(number, session: session, timeout: timeout)
            if res.ok || !(store.connected && store.session === session) { return res }
        }
        return BackupPresetReadResult(ok: false, error: "Preset \(number) did not settle in time.")
    }

    func serializeCurrentPreset(_ number: Int) async -> BackupSerializedPreset {
        await MainActor.run {
            guard let store else {
                return BackupSerializedPreset(ok: false, error: "Pedal disconnected.")
            }
            return store.serializePresetForBackup(number)
        }
    }

    func createBackupStorage(startedAt: Date, manifest: BackupManifest) async throws -> BackupStorageCreateResult {
        let lib = await MainActor.run { store?.backup.libraryStore }
        guard let lib else {
            return BackupStorageCreateResult(ok: false, error: "Library storage is unavailable.")
        }
        let res = try lib.createBackup(startedAt: startedAt, manifest: manifest)
        return BackupStorageCreateResult(ok: true, backupId: res.backupId, manifest: res.manifest)
    }

    func saveBackupStorage(
        backupId: String,
        backupData: Data?,
        manifest: BackupManifest?,
        marker: BackupMarkerUpdate
    ) async throws -> BackupStorageSaveResult {
        let (lib, shouldFail): (LibraryStore?, Bool) = await MainActor.run {
            guard let store else { return (nil, false) }
            var fail = false
            if backupData != nil {
                store.backup.backupSaveCallCount += 1
                if let target = store.backup.failCheckpointOnBackupSaveCall,
                   store.backup.backupSaveCallCount == target {
                    fail = true
                }
            }
            return (store.backup.libraryStore, fail)
        }
        if shouldFail {
            return BackupStorageSaveResult(ok: false, error: "Simulated checkpoint save failure.")
        }
        guard let lib else {
            return BackupStorageSaveResult(ok: false, error: "Library storage is unavailable.")
        }
        let res = try lib.saveBackup(
            backupId: backupId,
            backupData: backupData,
            manifest: manifest,
            interruptedMarker: marker
        )
        return BackupStorageSaveResult(ok: true, bytes: res.bytes, sha256: res.sha256, manifest: res.manifest)
    }
}
