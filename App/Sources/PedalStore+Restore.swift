// Phase D: Full & Selected-Preset Restore runner on PedalStore.
//
// Enforces all mandatory safety invariants:
//   1. Fail-closed backup SHA-256 verification before dry-run or restore (rejects malformed digests,
//      manifestInvalid, in_progress null-digest backups, format errors).
//   2. Fresh Mute Guitar Output read (originalMuteOutput = nil until fresh type-65 -> type-66
//      confirms exact 0 or 1); Mute ON requires post-write type-66 field 16 === 1; clears confirmed
//      mute state immediately on any later OFF or invalid report.
//   3. Zero stale-closure or post-await gaps: dynamically re-checks live confirmed Mute ON + !dirty
//      + !cancelled + !unmuteAborted + connected on every write and AFTER every await (including
//      metadata refreshes). Never clears dirty edits on a cancelled/blocked switch.
//   4. Settings unmute is blocked during restore (zero Mute OFF writes) AND aborts restore immediately.
//   5. Empty slots deleted (type 50) & verified emptyPresetEntry in fresh metadata list. Non-empty
//      slots applied via PresetImportPlan (zero type-137 reads for bypassed FX; skip unknown FX;
//      abort slot WITHOUT calling Save if any required apply step fails; check mic write return &
//      confirmation and abort on failure/mute loss). Saved via type 3 (Session.saveForRestore handles
//      Preset 1 omitted field 3 in type-112 / type-4 as index 0; ambiguous replies preserve dirty
//      state and require fresh list + unanimous state confirmation!).
//   6. Cleanup switches back to origin ONLY if switchedAny && live Mute ON && !dirty && origin exists;
//      requires fresh unanimous origin verification via Session.statesFromNow (never applying
//      conflicting replies before checking dirtiness); binds automatic Mute OFF to expectedGeneration;
//      re-validates active journal identity (backupId/runToken) inside .index.lock before EVERY Mute
//      OFF attempt & retry during "Restore Mute & Stop"; disables & guards when originalMuteOutput is
//      unknown (zero mute writes!); never auto-resumes or auto-unmutes on reconnect.

import Foundation
import Observation
import NanoCore

/// Thread-safe flags shared between `@MainActor` UI / monitoring reports and `RestoreRunner`.
final class RestoreFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var _unmuteAborted = false
    private var _muteConfirmedOn = false
    private var _externalPresetChanged = false
    private var _externalDirtyEdit = false
    private var _onGateClosed: (@Sendable () -> Void)? = nil

    func reset() {
        lock.withLock {
            _cancelled = false
            _unmuteAborted = false
            _muteConfirmedOn = false
            _externalPresetChanged = false
            _externalDirtyEdit = false
            _onGateClosed = nil
        }
    }

    func setOnGateClosed(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { _onGateClosed = handler }
    }

    private func fireGateClosed() {
        let cb = lock.withLock { _onGateClosed }
        cb?()
    }

    func requestCancel() {
        lock.withLock { _cancelled = true }
        fireGateClosed()
    }

    func abortForUnmuteAttempt() {
        lock.withLock {
            _unmuteAborted = true
            _cancelled = true
        }
        fireGateClosed()
    }

    func setMuteConfirmedOn(_ on: Bool) {
        lock.withLock { _muteConfirmedOn = on }
    }

    func clearMuteConfirmedOn() {
        let wasOn = lock.withLock { () -> Bool in
            let prev = _muteConfirmedOn
            _muteConfirmedOn = false
            return prev
        }
        if wasOn { fireGateClosed() }
    }

    func markExternalPresetChange() {
        lock.withLock { _externalPresetChanged = true }
        fireGateClosed()
    }

    func markExternalDirtyEdit() {
        lock.withLock { _externalDirtyEdit = true }
        fireGateClosed()
    }

    var isCancelled: Bool { lock.withLock { _cancelled } }
    var isUnmuteAborted: Bool { lock.withLock { _unmuteAborted } }
    var isMuteConfirmedOn: Bool { lock.withLock { _muteConfirmedOn } }
    var isExternalPresetChanged: Bool { lock.withLock { _externalPresetChanged } }
    var isExternalDirtyEdit: Bool { lock.withLock { _externalDirtyEdit } }

    /// Thread-safe synchronous predicate installed as `Session.mutatingWriteGate` while restore runs.
    var canTransmitMutatingWrite: Bool {
        lock.withLock { !_cancelled && !_unmuteAborted && _muteConfirmedOn && !_externalPresetChanged && !_externalDirtyEdit }
    }
}

/// Thread-safe synchronous gate flag used to scope and cancel held writes during "Restore Mute & Stop".
private final class RestoreStopGateFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Bool
    init(_ initial: Bool = true) { self.open = initial }
    var isOpen: Bool { lock.withLock { open } }
    func close() { lock.withLock { open = false } }
}

/// Interactive review session state backing the Pre-flight Dry-Run & Conflict Resolution sheet.
struct RestoreReviewSession: Identifiable {
    let id = UUID()
    let validatedBackup: RestoreValidatedBackup
    var localIrMap: [String: RestoreLocalIRInfo]
    var mode: RestoreMode = .full
    var selectedSlots: Set<Int>
    /// OFF by default per safety rule!
    var restoreSlots: Bool = false
    /// ON by default for Full Restore, OFF when switching to Selected Presets Only.
    var restoreFootswitches: Bool = true
    /// OFF by default per safety rule!
    var applyExpression: Bool = false
    var ensureEmptyCleared: Bool = true
    /// Explicit safety acknowledgement required on BOTH Full AND Selected-preset restore!
    var safetyAcked: Bool = false
    var missingCaptureChoices: [String: RestoreMissingChoice] = [:]
    var missingCabChoices: [String: RestoreMissingChoice] = [:]
    var uploadingLocalIrKey: String? = nil
    var localIrConfirmTarget: RestoreMissingCab? = nil
    var statusMessage: String? = nil

    var allRestorableSlots: [Int] {
        (validatedBackup.backup["presets"]?.arrayValue ?? [])
            .compactMap { entry -> Int? in
                guard let n = entry["number"]?.intValue, (1...64).contains(n),
                      entry["status"]?.stringValue != "failed" else { return nil }
                return n
            }
            .sorted()
    }

    var usedSlots: [Int] {
        (validatedBackup.backup["presets"]?.arrayValue ?? [])
            .compactMap { entry -> Int? in
                guard let n = entry["number"]?.intValue, (1...64).contains(n),
                      let st = entry["status"]?.stringValue, (st == "ok" || st == "partial"),
                      entry["preset"] != nil && entry["preset"] != .null else { return nil }
                return n
            }
            .sorted()
    }

    func toOptions() -> RestoreOptions {
        RestoreOptions(
            mode: mode,
            selectedSlots: selectedSlots.sorted(),
            restoreSlots: restoreSlots,
            restoreFootswitches: restoreFootswitches,
            applyExpression: applyExpression,
            ensureEmptyCleared: ensureEmptyCleared,
            missingCaptureChoices: missingCaptureChoices,
            missingCabChoices: missingCabChoices,
            allowUnexpectedChanges: false
        )
    }
}

struct RestoreUnexpectedChangesPrompt: Identifiable {
    let id = UUID()
    let journal: RestoreJournal
    let changes: [RestoreUnexpectedSlotChange]
}

@MainActor @Observable
final class RestoreState {
    var running = false
    var cancelRequested = false
    var phase: RestorePhase = .idle
    var progress: RestoreProgress? = nil
    var pickerOpen = false
    var pickerBackups: [LibraryBackupListItem] = []
    var reviewSession: RestoreReviewSession? = nil
    var blockedMessage: String? = nil
    var result: RestoreRunResult? = nil
    var activeJournal: RestoreJournal? = nil
    var journalInvalidWarning: String? = nil
    var unexpectedChangesPrompt: RestoreUnexpectedChangesPrompt? = nil
    var restoringMute = false

    @ObservationIgnored let flags = RestoreFlags()
    @ObservationIgnored var timing = RestoreTiming()
    @ObservationIgnored var settleMs: Int = 60
    /// Captures fresh 138 / 96 replies during restore read-back verification.
    @ObservationIgnored var fxCapture: ((Slot, [Float]) -> Void)? = nil
    @ObservationIgnored var cabCapture: ((CabSettings, Int?) -> Void)? = nil
    @ObservationIgnored var nextCabAskedToken: Int = 10_000
    /// True ONLY while `applyPresetPlanOnMain` / `savePresetSlotOnMain` is writing expected preset edits.
    @ObservationIgnored var applyingPreset: Bool = false
    /// Test hook: inject a single-attempt mismatch on a slot during reload read-back to test retry behavior.
    @ObservationIgnored var testHookMismatchOnce: (slot: Int, ampGainDelta: Int)? = nil
    @ObservationIgnored var testHookMismatchAlways: (slot: Int, ampGainDelta: Int)? = nil
    /// Test hook: run right before `savePresetSlot` to test generation-pinning invariants.
    @ObservationIgnored var testHookBeforeSave: (@MainActor () async -> Void)? = nil
    /// Test hook: observes `applyingPreset` immediately upon `applyPresetPlanOnMain` exit (before Save or teardown).
    @ObservationIgnored var testOnApplyPlanExit: (@MainActor (Bool) -> Void)? = nil
    /// Test hook: overrides the pre-Save event-fence timeout for deterministic timeout testing.
    @ObservationIgnored var testEventFenceTimeout: Duration? = nil
}

extension PedalStore {
    // MARK: - Recovery banner helpers (never auto-resume or auto-unmute on reconnect!)

    /// True ONLY when connected, device settings are read, no backup/restore is running, and the active
    /// restore journal records a KNOWN `Bool` `originalMuteOutput`. Disabled AND guarded when unknown (`nil`)!
    var canRestorePausedMute: Bool {
        connected
            && deviceSettings != nil
            && !backup.running
            && !backup.restoringMute
            && !restore.running
            && !restore.restoringMute
            && restore.activeJournal?.originalMuteOutput != nil
    }

    var canResumePausedRestore: Bool {
        connected
            && firstReadRefusal == nil
            && positionsRefusal == nil
            && !reorder.knowledge.unknown
            && state != nil
            && !loads.loading
            && !dirtyForPrompt
            && !restore.restoringMute
            && !backup.restoringMute
            && restoreBusyReason == nil
            && restore.activeJournal != nil
    }

    func refreshRestoreRecoveryBanner() {
        do {
            let lookup = try libraryStore.getRestoreJournal()
            restore.activeJournal = lookup.journal
            if lookup.journalInvalid {
                let bk = lookup.invalidBackupId.map { " (\($0))" } ?? ""
                restore.journalInvalidWarning = "A corrupt restore journal was found\(bk): \(lookup.error ?? "validation failed"). Check Mute Guitar Output in Settings."
            } else {
                restore.journalInvalidWarning = nil
            }
        } catch {
            restore.activeJournal = nil
            restore.journalInvalidWarning = "Could not inspect restore journal: \(error.localizedDescription)"
        }
    }

    /// Called immediately by `PedalStore+Monitoring` if a Settings unmute is attempted while restore runs.
    /// Zero Mute OFF writes are sent and the active restore aborts immediately!
    func abortRestoreForUnmuteAttempt() {
        guard restore.running else { return }
        restore.flags.abortForUnmuteAttempt()
        restore.cancelRequested = true
        append("Restore aborted immediately: Mute Guitar Output unmute was attempted in Settings.")
        toast("Restore aborted immediately because Mute Guitar Output unmute was attempted.")
    }

    /// Explicit "Restore Mute & Stop" action from the mid-restore recovery banner.
    /// - Disabled AND guarded when `originalMuteOutput` is `nil` (zero mute writes!).
    /// - Re-validates active journal identity `(backupId, runToken)` AND known `Bool` `originalMuteOutput`
    ///   inside `.index.lock` BEFORE EVERY Mute OFF attempt AND retry!
    /// - Propagates journal clear errors (never claims success if clear fails!).
    /// Synchronous `@MainActor` button entry point for "Restore Mute & Stop" (Round-2 P0 #1):
    /// Captures active journal, session, and connection generation AND claims `restore.restoringMute = true`
    /// SYNCHRONOUSLY BEFORE spawning `Task`, so a queued reconnect or Resume click can NEVER redirect Mute OFF!
    @discardableResult
    func startRestorePausedMuteAndStop() -> Bool {
        guard let journal = restore.activeJournal,
              journal.originalMuteOutput != nil,
              connected,
              let activeSession = session,
              deviceSettings != nil,
              !backup.running,
              !backup.restoringMute,
              !restore.running,
              !restore.restoringMute else {
            return false
        }
        let capturedConnection = firstRead.number
        restore.restoringMute = true
        Task {
            _ = await restorePausedMuteAndStop(
                pinnedSession: activeSession,
                pinnedJournal: journal,
                pinnedConnection: capturedConnection,
                alreadyClaimed: true
            )
        }
        return true
    }

    /// Explicit "Restore Mute & Stop" action from the mid-restore recovery banner.
    /// - Disabled AND guarded when `originalMuteOutput` is `nil` (zero mute writes!).
    /// - Re-validates active journal identity `(backupId, runToken)` AND known `Bool` `originalMuteOutput`
    ///   inside `.index.lock` BEFORE EVERY Mute OFF attempt AND retry!
    /// - Pins `session` + `firstRead.number` so a reconnect can NEVER redirect the Mute OFF write!
    /// - Propagates journal clear errors (never claims success if clear fails!).
    @discardableResult
    func restorePausedMuteAndStop(
        pinnedSession: Session? = nil,
        pinnedJournal: RestoreJournal? = nil,
        pinnedConnection: Int? = nil,
        alreadyClaimed: Bool = false
    ) async -> Bool {
        let journal = pinnedJournal ?? restore.activeJournal
        let activeSession = pinnedSession ?? session
        let capturedConnection = pinnedConnection ?? firstRead.number
        if !alreadyClaimed {
            guard journal != nil,
                  journal?.originalMuteOutput != nil,
                  connected,
                  activeSession != nil,
                  deviceSettings != nil,
                  !backup.running,
                  !backup.restoringMute,
                  !restore.running,
                  !restore.restoringMute else {
                return false
            }
            // Claim mutual-exclusion ownership SYNCHRONOUSLY BEFORE any disk or async work!
            restore.restoringMute = true
        }
        defer { restore.restoringMute = false }

        guard let journal,
              let wantMute = journal.originalMuteOutput,
              let activeSession,
              connected,
              session === activeSession,
              firstRead.number == capturedConnection,
              deviceSettings != nil,
              !backup.running,
              !backup.restoringMute,
              !restore.running else {
            return false
        }

        let backupId = journal.backupId
        let runToken = journal.runToken
        let libStore = libraryStore

        // Re-validate active journal identity inside `.index.lock` BEFORE any Mute write!
        do {
            let verified = try libStore.verifyRestoreJournal(backupId: backupId, runToken: runToken)
            guard verified.ok, let verifiedMute = verified.journal?.originalMuteOutput, verifiedMute == wantMute else {
                let err = verified.error ?? "Active restore journal changed; no Mute write was sent."
                append("Restore Mute & Stop refused: \(err)")
                toast(err)
                refreshRestoreRecoveryBanner()
                return false
            }
        } catch {
            let err = "Could not verify restore journal before restoring Mute: \(error.localizedDescription)"
            append("Restore Mute & Stop refused: \(err)")
            toast(err)
            refreshRestoreRecoveryBanner()
            return false
        }

        // Re-validate active journal identity inside `.index.lock` BEFORE EVERY Mute write attempt & retry!
        let verifyGuard: @Sendable () async -> String? = { [weak self] in
            let stateOk = await MainActor.run { () -> Bool in
                guard let self else { return false }
                return self.connected
                    && self.session === activeSession
                    && self.firstRead.number == capturedConnection
                    && !self.restore.running
                    && !self.backup.running
                    && self.restore.restoringMute
            }
            guard stateOk else {
                return "Pedal connection or editor state changed before restoring Mute; no Mute write was sent."
            }
            do {
                let v = try libStore.verifyRestoreJournal(backupId: backupId, runToken: runToken)
                guard v.ok, v.journal?.originalMuteOutput == wantMute else {
                    return v.error ?? "Active restore journal changed on disk; no Mute write was sent."
                }
                return nil
            } catch {
                return "Could not verify restore journal before Mute write: \(error.localizedDescription)"
            }
        }

        // Round-4 P0 (1): Install a real scoped gateToken covering monitoring writes during Restore Mute & Stop,
        // and cancel any held/timed-out Stop write synchronously + asynchronously BEFORE releasing ownership!
        let stopGate = RestoreStopGateFlag(true)
        let stopGateToken = await activeSession.setMutatingWriteGate({ stopGate.isOpen }, gateAllMonitoring: true)
        func tearDownStopGate() async {
            stopGate.close()
            activeSession.cancelGatedWriteSync(token: stopGateToken)
            await activeSession.cancelGatedWrites(token: stopGateToken)
            await activeSession.clearMutatingWriteGate(token: stopGateToken)
        }

        let res = await setAndConfirmMuteOutput(
            wantMute,
            timeout: restore.timing.muteTimeoutSeconds,
            retries: 1,
            expectedPresetForUnmute: nil,
            allowDirtyForUnmute: true,
            guardBeforeWrite: verifyGuard
        )
        await tearDownStopGate()
        guard res.confirmed, BackupPlan.isFreshExactMute(res, wantOn: wantMute) else {
            toast(res.error ?? "Could not confirm Mute Guitar Output \(wantMute ? "ON" : "OFF"). Check Settings → Device.")
            refreshRestoreRecoveryBanner()
            return false
        }

        do {
            _ = try libStore.clearRestoreJournal(backupId: backupId, runToken: runToken)
            refreshRestoreRecoveryBanner()
            toast("Mute Guitar Output restored to \(wantMute ? "ON" : "OFF") and restore stopped.")
            return true
        } catch {
            let err = "Mute restored to \(wantMute ? "ON" : "OFF"), but could not clear restore-journal.json: \(error.localizedDescription)"
            append("Restore Mute & Stop error: \(err)")
            toast(err)
            refreshRestoreRecoveryBanner()
            return false
        }
    }

    /// Safe explicit dismiss for a recovery banner whose `originalMuteOutput` is unknown (`nil`).
    /// Sends ZERO mute writes, performs an identity-checked clear under `.index.lock`, and surfaces any error!
    @discardableResult
    func dismissUnknownMuteRestoreJournal() -> Bool {
        guard !restore.running,
              !restore.restoringMute,
              !backup.running,
              !backup.restoringMute,
              let journal = restore.activeJournal,
              journal.originalMuteOutput == nil else {
            return false
        }
        do {
            _ = try libraryStore.clearRestoreJournal(backupId: journal.backupId, runToken: journal.runToken)
            refreshRestoreRecoveryBanner()
            toast("Restore banner dismissed. Check Mute Guitar Output in Settings → Device before playing.")
            return true
        } catch {
            let err = "Could not dismiss restore journal: \(error.localizedDescription)"
            append("Dismiss unknown-mute restore journal error: \(err)")
            toast(err)
            refreshRestoreRecoveryBanner()
            return false
        }
    }

    // MARK: - Pre-flight, Backup Picker, & Review Entry Points

    var restoreBusyReason: String? {
        restoreBusyReason(ignoreRestoreRunning: false)
    }

    func restoreBusyReason(ignoreRestoreRunning: Bool) -> String? {
        if !ignoreRestoreRunning && restore.running { return "A pedal restore is already in progress." }
        if restore.restoringMute || backup.restoringMute { return "Wait for Mute Guitar Output restoration to finish." }
        if backup.running { return "A pedal backup is in progress. Wait for it to finish." }
        if importingPreset || librarySendPreparing { return "A preset import is already running. Wait for it to finish." }
        if saving || uploading || scanning != nil || reorder.moving || auditions.capture.busy || auditions.ir.busy {
            return "Wait for the current pedal operation to finish before restoring."
        }
        if auditioning {
            return "Stop the active preview / audition before restoring."
        }
        if live.edits.waiting {
            return "An edit is still on its way to the pedal. Try again in a moment."
        }
        return nil
    }

    func buildRestorePreflightInput(isResume: Bool = false, ignoreRestoreRunning: Bool = false) -> RestorePreflightInput {
        let busy: String? = restoreBusyReason(ignoreRestoreRunning: ignoreRestoreRunning)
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

        let origin1Based = state.map { $0.presetIndex + 1 } ?? 0
        let unresolvedBackupId = (try? libraryStore.interruptedBackup())?.backupId ?? backup.interruptedMarker?.backupId
        let existingJournalId: String?
        if isResume {
            existingJournalId = nil
        } else {
            let lookup = try? libraryStore.getRestoreJournal()
            existingJournalId = lookup?.journal?.backupId ?? (lookup?.journalInvalid == true ? (lookup?.invalidBackupId ?? "corrupt journal") : nil)
        }

        return RestorePreflightInput(
            connected: connected,
            busyReason: busy,
            listReady: listReady,
            listUnknownReason: listReason,
            dirty: dirtyForPrompt,
            muteOutput: muteOutput,
            originPreset: origin1Based,
            unresolvedBackupRecoveryId: unresolvedBackupId,
            existingRestoreJournalId: existingJournalId,
            isResume: isResume
        )
    }

    func buildRestorePedalSnapshot() -> RestorePedalSnapshot {
        var capSlots: [Int: String] = [:]
        if let names = metadata?.captureNames {
            for idx in 0..<min(25, names.count) { capSlots[idx + 1] = names[idx] }
        }
        var cabSlots: [Int: String] = [:]
        if let names = metadata?.irNames {
            for idx in 0..<min(5, names.count) { cabSlots[idx + 1] = names[idx] }
        }
        let empty1Based = Set((metadata?.emptyPresets ?? []).map { $0 + 1 })
        var pNames: [Int: String] = [:]
        if let names = metadata?.presetNames {
            for idx in 0..<min(64, names.count) { pNames[idx + 1] = names[idx] }
        }
        var fsMap: [String: Int?] = ["IA": nil, "IB": nil, "IIA": nil, "IIB": nil]
        if let fs = footswitch {
            for slot in FootswitchSlot.allCases {
                let idx = fs[slot]
                fsMap[slot.label] = (0..<64).contains(idx) ? (idx + 1) : nil
            }
        }
        return RestorePedalSnapshot(
            captureSlots: capSlots,
            cabSlots: cabSlots,
            library: library,
            emptyPresets: empty1Based,
            presetNames: pNames,
            footswitches: fsMap,
            currentCaptureHash: state?.captureId,
            currentCaptureSlot: captureSlot,
            currentCabMic: cab.mic,
            currentCabPosition: cab.position,
            firmware: state?.firmware,
            tempoIsGlobal: tempoIsGlobal,
            externalMidiClock: tempoLocked
        )
    }

    /// Entry point for `File → Restore from Backup…` menu item.
    func openRestoreBackupPicker() {
        guard !restore.running && !restore.restoringMute && !backup.running && !backup.restoringMute else {
            restore.blockedMessage = restoreBusyReason ?? "Another pedal operation is in progress."
            return
        }
        do {
            let list = try libraryStore.listBackups()
            if list.isEmpty {
                restore.blockedMessage = "No pedal backups are stored in Nano Cortex Library/backups/ yet. Use File → Back Up Pedal… or import a .nano-backup.json file in the Library tab first."
                return
            }
            restore.pickerBackups = list
            restore.pickerOpen = true
        } catch {
            restore.blockedMessage = "Could not list backups: \(error.localizedDescription)"
        }
    }

    /// Entry point from Pedal Backups inspector `Restore…` button or backup picker.
    /// Strictly validates verified SHA-256 & manifest + pedal preflight BEFORE opening the Review sheet.
    @discardableResult
    func requestRestoreBackup(backupId: String) async -> Bool {
        restore.pickerOpen = false

        // 1. Load & strictly verify backup SHA-256 against actual disk bytes (fail closed!).
        let validated: RestoreValidatedBackup
        switch loadAndValidateBackupForRestore(backupId: backupId) {
        case .failure(let err):
            restore.blockedMessage = err.error
            return false
        case .success(let v):
            validated = v
        }

        // 2. Check pedal pre-flight (connected, !busy, positions known, !dirty, Mute readable, no journal conflict)
        let pf = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: false))
        if !pf.ok {
            restore.blockedMessage = pf.message ?? "Cannot start restore right now."
            return false
        }

        // 3. Ensure pedal library is loaded for accurate dry-run diff
        _ = await ensureLibrary()
        let pfAfter = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: false))
        if !pfAfter.ok {
            restore.blockedMessage = pfAfter.message ?? "Pedal state changed while preparing restore."
            return false
        }

        let localIrs = lookupVerifiedLocalIRs(for: validated.backup)
        let usedSlots = Set((validated.backup["presets"]?.arrayValue ?? []).compactMap { entry -> Int? in
            guard let n = entry["number"]?.intValue, (1...64).contains(n),
                  let st = entry["status"]?.stringValue, (st == "ok" || st == "partial"),
                  entry["preset"] != nil && entry["preset"] != .null else { return nil }
            return n
        })

        restore.blockedMessage = nil
        restore.reviewSession = RestoreReviewSession(
            validatedBackup: validated,
            localIrMap: localIrs,
            mode: .full,
            selectedSlots: usedSlots,
            restoreSlots: false,
            restoreFootswitches: true,
            applyExpression: false,
            ensureEmptyCleared: true,
            safetyAcked: false
        )
        return true
    }

    func loadAndValidateBackupForRestore(backupId: String) -> Result<RestoreValidatedBackup, RestoreBackupValidationFailure> {
        let libStore = libraryStore
        do {
            // `getBackup` strictly enforces valid manifest, valid 64-hex SHA-256, AND actual-bytes SHA-256 match!
            let rec = try libStore.getBackup(backupId: backupId)
            return RestorePlan.validateBackupForRestore(
                backupId: rec.backupId,
                backup: rec.backup,
                rawBackupData: rec.rawData,
                manifest: rec.manifest,
                manifestValid: true,
                digestVerified: true,
                manifestError: nil,
                checker: .shared
            )
        } catch {
            return .failure(RestoreBackupValidationFailure(
                code: "backup_unverified",
                error: error.localizedDescription,
                findings: []
            ))
        }
    }

    func lookupVerifiedLocalIRs(for backup: JSONValue) -> [String: RestoreLocalIRInfo] {
        var map: [String: RestoreLocalIRInfo] = [:]
        var seen = Set<String>()
        for entry in backup["presets"]?.arrayValue ?? [] {
            guard let cab = entry["preset"]?["cab"],
                  cab["on"]?.boolValue == true,
                  let name = cab["name"]?.stringValue, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let key = RestorePlan.cabKey(for: cab)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            let md5 = cab["wav"]?["md5"]?.stringValue
            if let info = libraryStore.findVerifiedLocalIR(md5: md5, name: name) {
                map[key] = info
                map["md5:\(info.md5)"] = info
            }
        }
        return map
    }

    /// Re-checks pedal slots, library, and cached local IRs while the Review sheet is open.
    func recheckPedalForRestoreReview() async {
        guard var rev = restore.reviewSession else { return }
        if connected {
            _ = await readTheList()
            library = nil
            _ = await ensureLibrary()
        }
        rev.localIrMap = lookupVerifiedLocalIRs(for: rev.validatedBackup.backup)
        rev.statusMessage = "Re-checked pedal slots, library, and local IRs."
        restore.reviewSession = rev
    }

    /// Uploads a verified local IR WAV (`irs/<md5>.wav`) to the pedal's IR library ONLY after:
    ///   1. Full pedal pre-flight passes BEFORE reading;
    ///   2. `LibraryStore.readVerifiedLocalIR` validates regular file, `<= 1 MB`, matching MD5, AND full RIFF/WAVE chunks (`WAVCheck.check`);
    ///   3. Explicit user confirmation (caller triggers after user confirms);
    ///   4. Full pedal pre-flight RE-PASSES after confirmation!
    @discardableResult
    func uploadVerifiedLocalIrForRestore(_ cabItem: RestoreMissingCab) async -> Result<String, IRError> {
        let pfPre = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: false))
        guard pfPre.ok else {
            return .failure(IRError(pfPre.message ?? "Pedal is not ready to receive a local IR WAV."))
        }
        guard let activeSession = session, connected, !uploading, !auditioning else {
            return .failure(IRError("Wait for the current transfer or stop the active preview before sending a local IR WAV."))
        }
        if await activeSession.streamBusy != nil {
            return .failure(IRError("Another transfer to the pedal is still running. Try again when it finishes."))
        }

        let verified: LibraryVerifiedLocalIR
        do {
            guard let rd = try libraryStore.readVerifiedLocalIR(md5: cabItem.localIr?.md5 ?? cabItem.wavMd5, name: cabItem.name) else {
                return .failure(IRError("No verified local IR WAV was found for “\(cabItem.name)”."))
            }
            // Defense-in-depth RIFF/WAVE chunk + frame-alignment + MD5 re-check on exact bytes before transmit.
            _ = try LibraryStore.validateIrWav(rd.wavBytes)
            let bytes = [UInt8](rd.wavBytes)
            guard Transfer.md5Hex(bytes) == rd.info.md5 else {
                return .failure(IRError("Local IR WAV MD5 mismatch; upload refused."))
            }
            verified = rd
        } catch {
            return .failure(IRError(error.localizedDescription))
        }

        // Re-check preflight immediately before transmitting!
        let pfPost = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: false))
        guard pfPost.ok, connected, session === activeSession, !uploading, !auditioning else {
            return .failure(IRError(pfPost.message ?? "Pedal state changed before sending local IR WAV; nothing was sent."))
        }

        uploading = true
        lastAction = "Sending local IR \(cabItem.name)…"
        defer {
            uploading = false
            lastAction = ""
        }

        do {
            let m = verified.info.md5
            let localProductId = "\(m.prefix(8))-\(m.dropFirst(8).prefix(4))-\(m.dropFirst(12).prefix(4))-\(m.dropFirst(16).prefix(4))-\(m.dropFirst(20).prefix(12))"
            let reply = try await activeSession.uploadIR(
                wav: [UInt8](verified.wavBytes),
                productId: localProductId,
                filename: verified.info.filename,
                name: cabItem.name
            )
            guard reply.ok else {
                return .failure(IRError("The pedal refused local IR “\(cabItem.name)”" + (reply.message.isEmpty ? "." : ": \(reply.message)")))
            }
            library = nil
            _ = await ensureLibrary()
            await recheckPedalForRestoreReview()
            let msg = "Loaded local IR “\(cabItem.name)” into the pedal’s IR library."
            append(msg)
            toast(msg)
            return .success(msg)
        } catch {
            let msg = "Could not send local IR “\(cabItem.name)”: \(transferMessage(error))"
            append(msg)
            return .failure(IRError(msg))
        }
    }

    // MARK: - Start, Resume, and Cancel Restore

    func confirmAndStartRestore() {
        guard let rev = restore.reviewSession, rev.safetyAcked else { return }
        let pf = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: false))
        guard pf.ok, let activeSession = session else {
            restore.blockedMessage = pf.message ?? "Connect your Nano Cortex before restoring."
            restore.reviewSession = nil
            return
        }
        let validated = rev.validatedBackup
        let opts = rev.toOptions()
        restore.reviewSession = nil
        // Claim ownership and capture active session SYNCHRONOUSLY before spawning Task!
        claimRestoreOwnershipSync()
        Task {
            _ = await runMutedRestore(
                validatedBackup: validated,
                options: opts,
                resumeJournal: nil,
                presentResultSheet: true,
                pinnedSession: activeSession,
                alreadyClaimed: true
            )
        }
    }

    func resumePausedRestore(allowUnexpectedChanges: Bool = false) {
        guard let journal = restore.activeJournal else { return }
        let pf = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: true))
        guard pf.ok, let activeSession = session else {
            restore.blockedMessage = pf.message ?? "Cannot resume restore right now."
            return
        }
        restore.unexpectedChangesPrompt = nil
        // Claim ownership AND capture session SYNCHRONOUSLY BEFORE any Task/await so Restore Mute & Stop cannot race!
        claimRestoreOwnershipSync()

        switch loadAndValidateBackupForRestore(backupId: journal.backupId) {
        case .failure(let err):
            releaseRestoreOwnershipSync()
            restore.blockedMessage = "Cannot resume restore: \(err.error)"
        case .success(let validated):
            var opts = RestoreOptions(
                mode: journal.mode,
                selectedSlots: journal.targetSlots,
                restoreSlots: journal.restoreSlots,
                restoreFootswitches: journal.restoreFootswitches,
                applyExpression: journal.applyExpression,
                ensureEmptyCleared: journal.ensureEmptyCleared,
                missingCaptureChoices: journal.missingCaptureChoices,
                missingCabChoices: journal.missingCabChoices,
                allowUnexpectedChanges: allowUnexpectedChanges
            )
            opts.allowUnexpectedChanges = allowUnexpectedChanges
            Task {
                let res = await runMutedRestore(
                    validatedBackup: validated,
                    options: opts,
                    resumeJournal: journal,
                    presentResultSheet: true,
                    pinnedSession: activeSession,
                    alreadyClaimed: true
                )
                if res.code == "unexpected_pedal_change", !res.unexpectedChanges.isEmpty {
                    restore.result = nil
                    restore.unexpectedChangesPrompt = RestoreUnexpectedChangesPrompt(journal: journal, changes: res.unexpectedChanges)
                }
            }
        }
    }

    private func claimRestoreOwnershipSync() {
        restore.running = true
        restore.cancelRequested = false
        restore.flags.reset()
        restore.phase = .precheck
        restore.progress = RestoreProgress(
            phase: .precheck,
            done: 0,
            total: 0,
            message: "Preparing restore…",
            muteStatus: "Mute Guitar Output: reading…"
        )
        restore.result = nil
        lastAction = "Restoring pedal from backup…"
    }

    private func releaseRestoreOwnershipSync() {
        restore.running = false
        restore.applyingPreset = false
        restore.cancelRequested = false
        restore.flags.clearMuteConfirmedOn()
        restore.fxCapture = nil
        restore.cabCapture = nil
        restore.progress = nil
        lastAction = ""
    }

    func cancelRestore() {
        guard restore.running else { return }
        restore.cancelRequested = true
        restore.flags.requestCancel()
    }

    /// Executes the full Phase D muted restore state machine on the connected session.
    @discardableResult
    func runMutedRestore(
        validatedBackup: RestoreValidatedBackup,
        options: RestoreOptions = RestoreOptions(),
        resumeJournal: RestoreJournal? = nil,
        presentResultSheet: Bool = false,
        pinnedSession: Session? = nil,
        alreadyClaimed: Bool = false
    ) async -> RestoreRunResult {
        if !alreadyClaimed {
            let pf = RestorePlan.checkPreflight(buildRestorePreflightInput(isResume: resumeJournal != nil))
            if !pf.ok {
                let err = pf.message ?? "Cannot start restore right now."
                if presentResultSheet { restore.blockedMessage = err }
                return RestoreRunResult(
                    ok: false,
                    phase: .failed,
                    code: pf.code?.rawValue ?? "preflight_failed",
                    error: err,
                    backupId: validatedBackup.backupId,
                    mode: resumeJournal?.mode ?? options.mode
                )
            }
        }
        guard let activeSession = pinnedSession ?? session,
              connected,
              session === activeSession else {
            if alreadyClaimed { releaseRestoreOwnershipSync() }
            let err = "Connect your Nano Cortex before restoring."
            if presentResultSheet { restore.blockedMessage = err }
            return RestoreRunResult(ok: false, phase: .failed, code: "disconnected", error: err, backupId: validatedBackup.backupId)
        }
        if !alreadyClaimed {
            claimRestoreOwnershipSync()
        }

        let flags = restore.flags
        // Install tokenized synchronous thread-safe write gate + immediate cancellation hook on Session
        // so cancel / dirty / footswitch / mute-loss cancels held in-flight writes BEFORE BLE delivery,
        // and cleanup clears ONLY this run's token (never a subsequent run's gate!).
        let gateToken = await activeSession.setMutatingWriteGate { flags.canTransmitMutatingWrite }
        // Round-4 P0 (3): Cancel the in-flight gated write SYNCHRONOUSLY (zero actor hop!) on gate close so a held
        // write in BluetoothTransport / transport cannot be submitted before cancellation, and also drain queued jobs.
        flags.setOnGateClosed {
            activeSession.cancelGatedWriteSync(token: gateToken)
            Task { await activeSession.cancelGatedWrites(token: gateToken) }
        }

        let env = StoreRestoreEnvironment(store: self, session: activeSession)
        let result = await RestoreRunner.run(
            validatedBackup: validatedBackup,
            env: env,
            options: options,
            resumeJournal: resumeJournal,
            checker: .shared,
            timing: restore.timing,
            isCancelRequested: { flags.isCancelled },
            isUnmuteAborted: { flags.isUnmuteAborted },
            onState: { [weak self] phase in
                await MainActor.run {
                    self?.restore.phase = phase
                }
            },
            onProgress: { [weak self] prog in
                await MainActor.run {
                    self?.restore.progress = prog
                    if !prog.message.isEmpty { self?.lastAction = prog.message }
                }
            }
        )

        flags.setOnGateClosed(nil)
        // Round-3 P0 (3) + P1 (4) + Round-4 P0 (3): Synchronously cancel + drain any lingering/timed-out held gated
        // writes (including automatic Mute OFF) scoped strictly to `gateToken` BEFORE uninstalling this run's gate!
        activeSession.cancelGatedWriteSync(token: gateToken)
        await activeSession.cancelGatedWrites(token: gateToken)
        await activeSession.clearMutatingWriteGate(token: gateToken)
        releaseRestoreOwnershipSync()
        restore.phase = result.phase
        refreshRestoreRecoveryBanner()

        append("Pedal restore finished (\(result.phase.rawValue)) for backups/\(result.backupId ?? "?") [verified=\(result.counts.verified), warnings=\(result.counts.verifiedWithWarnings), skipped=\(result.counts.skipped), alreadyEmpty=\(result.counts.skippedAlreadyEmpty), mismatch=\(result.counts.mismatch), failed=\(result.counts.failed)]")

        if presentResultSheet {
            restore.result = result
        }
        return result
    }
}

// MARK: - StoreRestoreEnvironment (PedalStore adapter for RestoreRunner)

private final class StoreRestoreEnvironment: RestoreEnvironment, @unchecked Sendable {
    private weak var store: PedalStore?
    private let session: Session

    init(store: PedalStore, session: Session) {
        self.store = store
        self.session = session
    }

    func preflightInput(isResume: Bool) async -> RestorePreflightInput {
        await MainActor.run {
            guard let store else {
                return RestorePreflightInput(connected: false, listReady: false, dirty: false, muteOutput: nil, originPreset: 0, isResume: isResume)
            }
            return store.buildRestorePreflightInput(isResume: isResume, ignoreRestoreRunning: true)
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
        }
    }

    func isMuteConfirmedOn() async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.connected
                && store.session === self.session
                && store.restore.flags.isMuteConfirmedOn
                && !store.monitor.pending.contains(.outputs)
                && store.monitor.reportedOutputsRaw == 1
        }
    }

    func markMuteConfirmedOn(_ on: Bool) async {
        await MainActor.run {
            guard let store else { return }
            if on && store.monitor.reportedOutputsRaw == 1 {
                store.restore.flags.setMuteConfirmedOn(true)
            } else {
                store.restore.flags.clearMuteConfirmedOn()
            }
        }
    }

    func isDirty() async -> Bool {
        await MainActor.run {
            guard let store else { return false }
            return store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
        }
    }

    func currentPresetNumber() async -> Int {
        await MainActor.run {
            guard let store, !store.loads.loading, let st = store.state else { return 0 }
            return st.presetIndex + 1
        }
    }

    func currentPresetGeneration() async -> UInt64? {
        await session.currentPresetGeneration
    }

    func externalPresetChangeDetected() async -> Bool {
        await MainActor.run {
            store?.restore.flags.isExternalPresetChanged ?? false
        }
    }

    func externalDirtyEditDetected() async -> Bool {
        await MainActor.run {
            store?.restore.flags.isExternalDirtyEdit ?? false
        }
    }

    func isPresetEmpty(_ number: Int) async -> Bool {
        await MainActor.run {
            guard let store, (1...64).contains(number) else { return false }
            return store.presetIsEmpty(number - 1)
        }
    }

    func presetName(_ number: Int) async -> String? {
        await MainActor.run {
            guard let store, (1...64).contains(number) else { return nil }
            return store.storedName(number - 1)
        }
    }

    func captureSlotName(_ slot: Int) async -> String? {
        await MainActor.run {
            guard let store, let names = store.metadata?.captureNames, (1...names.count).contains(slot) else { return nil }
            return names[slot - 1]
        }
    }

    func footswitchPreset(_ label: String) async -> Int? {
        await MainActor.run {
            guard let store, let fs = store.footswitch,
                  let slot = FootswitchSlot.allCases.first(where: { $0.label == label }) else { return nil }
            let idx = fs[slot]
            return (0..<64).contains(idx) ? (idx + 1) : nil
        }
    }

    func fwAtLeast23() async -> Bool {
        await MainActor.run {
            guard let store else { return true }
            return store.tempo23
        }
    }

    func buildPedalSnapshot() async -> RestorePedalSnapshot {
        await MainActor.run {
            guard let store else { return RestorePedalSnapshot() }
            return store.buildRestorePedalSnapshot()
        }
    }

    func stopAudition() async -> Bool {
        await stopAuditionOnMain()
    }

    @MainActor
    private func stopAuditionOnMain() async -> Bool {
        guard let store else { return false }
        return await store.stopAnyAudition("restoring a backup")
    }

    func readFreshListAndLibrary(timeout: TimeInterval) async -> RestoreListAndLibraryResult {
        await readFreshListAndLibraryOnMain(timeout: timeout)
    }

    @MainActor
    private func readFreshListAndLibraryOnMain(timeout: TimeInterval) async -> RestoreListAndLibraryResult {
        guard let store, store.connected, store.session === session else {
            return RestoreListAndLibraryResult(ok: false, error: "Pedal disconnected.")
        }
        let freshMeta: Metadata
        let freshState: StateDump
        do {
            (freshMeta, freshState) = try await session.readAll()
        } catch {
            return RestoreListAndLibraryResult(ok: false, error: "Could not read the 64-preset list from the pedal: \(error)")
        }
        guard store.connected, store.session === session else {
            return RestoreListAndLibraryResult(ok: false, error: "Pedal disconnected while reading the preset list.")
        }
        if store.metadata != freshMeta { store.listNumber += 1 }
        store.metadata = freshMeta
        store.positions = .known
        if freshState.dirty { store.dirty = true }

        let freshLib: Library
        do {
            freshLib = try await session.requestLibrary()
        } catch {
            return RestoreListAndLibraryResult(ok: false, error: "Could not read the pedal library: \(error)")
        }
        guard store.connected, store.session === session else {
            return RestoreListAndLibraryResult(ok: false, error: "Pedal disconnected while reading the pedal library.")
        }
        store.library = freshLib

        let empty1Based = Set(freshMeta.emptyPresets.map { $0 + 1 })
        var pNames: [Int: String] = [:]
        for idx in 0..<min(64, freshMeta.presetNames.count) {
            pNames[idx + 1] = freshMeta.presetNames[idx]
        }
        return RestoreListAndLibraryResult(
            ok: true,
            presetCount: freshMeta.presetNames.count,
            captureSlotCount: freshMeta.captureNames.count,
            cabSlotCount: freshMeta.irNames.count,
            emptyPresets: empty1Based,
            presetNames: pNames,
            listToken: store.listNumber
        )
    }

    func readFreshMuteOutput(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        await readFreshMuteOnMain(timeout: timeout, retries: retries)
    }

    @MainActor
    private func readFreshMuteOnMain(timeout: TimeInterval, retries: Int) async -> BackupMuteReadResult {
        guard let store, store.connected, store.session === session else {
            return BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
        }
        return await store.readFreshMuteOutput(timeout: timeout, retries: retries)
    }

    func setAndConfirmMuteOutput(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        guardBeforeWrite: (@Sendable () async -> String?)?
    ) async -> BackupMuteReadResult {
        await setAndConfirmMuteOnMain(
            on,
            timeout: timeout,
            retries: retries,
            expectedPresetForUnmute: expectedPresetForUnmute,
            guardBeforeWrite: guardBeforeWrite
        )
    }

    @MainActor
    private func setAndConfirmMuteOnMain(
        _ on: Bool,
        timeout: TimeInterval,
        retries: Int,
        expectedPresetForUnmute: Int?,
        guardBeforeWrite: (@Sendable () async -> String?)?
    ) async -> BackupMuteReadResult {
        guard let store, store.connected, store.session === session else {
            return BackupMuteReadResult(ok: false, fresh: false, confirmed: false, error: "Pedal disconnected.")
        }
        return await store.setAndConfirmMuteOutput(
            on,
            timeout: timeout,
            retries: retries,
            expectedPresetForUnmute: expectedPresetForUnmute,
            allowDirtyForUnmute: false,
            guardBeforeWrite: guardBeforeWrite
        )
    }

    func loadAndSettlePreset(
        _ number: Int,
        timeout: TimeInterval,
        retries: Int,
        originRestore: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreSwitchResult {
        await loadAndSettleOnMain(number, timeout: timeout, retries: retries, originRestore: originRestore, canSwitch: canSwitch)
    }

    @MainActor
    private func loadAndSettleOnMain(
        _ number: Int,
        timeout: TimeInterval,
        retries: Int,
        originRestore: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreSwitchResult {
        guard let store else { return RestoreSwitchResult(ok: false, error: "Pedal disconnected.") }
        store.restore.applyingPreset = false
        let index = number - 1
        guard (0..<64).contains(index) else {
            return RestoreSwitchResult(ok: false, error: "Invalid preset slot \(number).")
        }

        let wasLoadingBefore = store.loads.loading
        var sentAny = false
        var why: String?   // what the pedal said, if anything: then it did respond
        for _ in 0...max(0, retries) {
            // Re-check dynamic switch guard (live Mute ON + !dirty + !cancelled + connected) BEFORE EVERY attempt & retry!
            if let abortCode = await canSwitch() {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: abortCode, error: "Switch to Preset \(number) aborted (\(abortCode)).")
            }
            guard store.connected, store.session === session else {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "disconnected", error: "Pedal disconnected.")
            }
            guard !store.restore.flags.isCancelled, !store.restore.flags.isUnmuteAborted else {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "cancelled", error: "Restore cancelled before switching to Preset \(number).")
            }
            guard !store.restore.flags.isExternalPresetChanged else {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "preset_changed_on_device", error: "Preset changed on device before switching to Preset \(number).")
            }
            guard store.restore.flags.isMuteConfirmedOn,
                  !store.monitor.pending.contains(.outputs),
                  store.monitor.reportedOutputsRaw == 1 else {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "mute_lost", error: "Mute Guitar Output left confirmed ON before switching to Preset \(number).")
            }
            guard !store.dirtyForPrompt, store.state?.dirty != true else {
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "dirty", error: "Unsaved edits present before switching to Preset \(number); preserving dirty edits.")
            }

            let previousPresetIndex = store.state?.presetIndex
            let load = store.loads.began(expecting: index)
            do {
                let st = try await session.selectPreset(index: index, timeout: timeout)
                // Type-29 switch actually reached the pedal!
                sentAny = true
                guard store.connected, store.session === session else {
                    store.finishLoad(load)
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: true, code: "disconnected", error: "Pedal disconnected.")
                }

                // Helper for Round-2 P0 (3): NEVER unlock stale old preset if the pedal actually switched to a
                // different preset! Keep locked (`loads.loading == true`) + mark `reorder.knowledge.readFailed()`
                // so neither edits nor Resume can target the stale old sound until re-synced.
                func handlePostSendAbort(code: String, message: String, preserveDirty: Bool) -> RestoreSwitchResult {
                    if preserveDirty { store.dirty = true }
                    if !wasLoadingBefore && !sentAny && st.presetIndex == previousPresetIndex {
                        store.loads.cancelPreservingCurrent(load)
                    } else if !wasLoadingBefore && st.presetIndex == previousPresetIndex && store.state?.presetIndex == previousPresetIndex {
                        store.loads.cancelPreservingCurrent(load)
                    } else {
                        // Pedal diverged from stale old `store.state` — stay locked and mark preset state unknown!
                        store.reorder.knowledge.readFailed()
                    }
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: true, code: code, error: message)
                }

                if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit || st.dirty {
                    return handlePostSendAbort(code: "dirty", message: "Unsaved edits appeared while loading Preset \(number); preserving dirty edits.", preserveDirty: true)
                }
                if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted {
                    return handlePostSendAbort(code: "cancelled", message: "Restore cancelled while loading Preset \(number).", preserveDirty: false)
                }
                if store.restore.flags.isExternalPresetChanged {
                    return handlePostSendAbort(code: "preset_changed_on_device", message: "Preset changed externally while loading Preset \(number).", preserveDirty: false)
                }
                if !store.restore.flags.isMuteConfirmedOn || store.monitor.pending.contains(.outputs) || store.monitor.reportedOutputsRaw != 1 {
                    return handlePostSendAbort(code: "mute_lost", message: "Mute Guitar Output left confirmed ON while loading Preset \(number).", preserveDirty: false)
                }
                if let abortCode = await canSwitch() {
                    let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
                    return handlePostSendAbort(code: abortCode, message: "Restore stopped while loading Preset \(number) (\(abortCode)).", preserveDirty: keepDirty)
                }
                if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit || store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted {
                    let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
                    return handlePostSendAbort(code: keepDirty ? "dirty" : "cancelled", message: "Restore stopped before applying Preset \(number).", preserveDirty: keepDirty)
                }
                guard st.presetIndex == index else {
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
                if let abortCode = await canSwitch() {
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: true, code: abortCode, error: "Restore stopped while loading Preset \(number) (\(abortCode)).")
                }
                let pinnedGen = await session.currentPresetGeneration
                return RestoreSwitchResult(ok: true, sentSwitch: true, pinnedGeneration: pinnedGen)
            } catch TransportError.notSent, TransportError.presetChanged {
                // Frame was cancelled/blocked BEFORE reaching the pedal — ONLY unlock `loads` if NO prior attempt
                // switched the pedal (`!sentAny`) AND state wasn't already locked (`!wasLoadingBefore`)!
                let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
                if keepDirty { store.dirty = true }
                if !sentAny && !wasLoadingBefore {
                    store.loads.cancelPreservingCurrent(load)
                } else {
                    store.reorder.knowledge.readFailed()
                }
                if keepDirty {
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "dirty", error: "Switch to Preset \(number) cancelled before delivery; preserving dirty edits.")
                }
                if store.restore.flags.isExternalPresetChanged {
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "preset_changed_on_device", error: "Switch to Preset \(number) cancelled before delivery due to external preset change.")
                }
                if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted {
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "cancelled", error: "Switch to Preset \(number) cancelled before delivery.")
                }
                if !store.restore.flags.isMuteConfirmedOn || store.monitor.pending.contains(.outputs) || store.monitor.reportedOutputsRaw != 1 {
                    return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "mute_lost", error: "Switch to Preset \(number) cancelled before delivery due to Mute loss.")
                }
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: sentAny, code: "not_sent", error: "Switch to Preset \(number) was not sent to the pedal.")
            } catch TransportError.cancelledAfterSubmission {
                // Round-3 P0 (1): Submitted to underlying transport before cancellation — pedal MAY have switched!
                // Never unlock stale old preset; mark state unknown and report sentSwitch = true.
                sentAny = true
                if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit { store.dirty = true }
                store.reorder.knowledge.readFailed()
                return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: true, code: "cancelled_after_submit", error: "Switch to Preset \(number) was cancelled after submission; pedal state must be re-synced.")
            } catch {
                // Round-4 P0 (2): Uncertain outcome (type-29 may have reached or DID reach the pedal — e.g. follow-up
                // type-1 timed out!) — keep `loads.loading == true` (NEVER unlock stale old preset) and mark sentAny!
                sentAny = true
                store.reorder.knowledge.readFailed()
                store.append("Restore preset load \(number) failed: \(error)")
                if let no = error as? PresetRefused {
                    why = "\(no)"
                    if let edits = await store.unsavedAfterRefusal(no, session: session, timeout: timeout) {
                        return RestoreSwitchResult(ok: false, aborted: true, sentSwitch: true, code: edits.code, error: "\(no) \(edits.reason)")
                    }
                }
            }
        }
        return RestoreSwitchResult(ok: false, sentSwitch: sentAny, code: why == nil ? nil : "refused", error: why ?? "Preset \(number) did not respond in time.")
    }

    /// Fresh unanimous origin verification using `Session.statesFromNow` + fresh metadata list!
    /// Never applies conflicting replies before checking dirtiness; retains dirty on conflict and fails closed!
    func verifyFreshOriginState(_ originPreset: Int, timeout: TimeInterval) async -> RestoreOriginVerifyResult {
        await verifyFreshOriginOnMain(originPreset, timeout: timeout)
    }

    @MainActor
    private func verifyFreshOriginOnMain(_ originPreset: Int, timeout: TimeInterval) async -> RestoreOriginVerifyResult {
        guard let store, store.connected, store.session === session else {
            return RestoreOriginVerifyResult(ok: false, reason: "disconnected")
        }
        guard store.restore.flags.isMuteConfirmedOn,
              !store.monitor.pending.contains(.outputs),
              store.monitor.reportedOutputsRaw == 1 else {
            return RestoreOriginVerifyResult(ok: false, reason: "mute_lost")
        }
        guard !store.restore.flags.isCancelled, !store.restore.flags.isUnmuteAborted else {
            return RestoreOriginVerifyResult(ok: false, reason: "cancelled")
        }
        guard !store.dirtyForPrompt, store.state?.dirty != true else {
            return RestoreOriginVerifyResult(ok: false, reason: "dirty")
        }
        guard !store.loads.loading else {
            return RestoreOriginVerifyResult(ok: false, reason: "state_busy")
        }

        // 1. Fresh metadata list read to confirm origin slot is still non-empty on the pedal!
        guard await store.readTheList() else {
            return RestoreOriginVerifyResult(ok: false, reason: "list_unconfirmed")
        }
        guard store.connected, store.session === session,
              store.restore.flags.isMuteConfirmedOn,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted else {
            return RestoreOriginVerifyResult(ok: false, reason: "state_changed")
        }
        if store.presetIsEmpty(originPreset - 1) {
            return RestoreOriginVerifyResult(ok: false, empty: true, reason: "origin_empty")
        }

        // 2. Fresh unanimous state read via `Session.statesFromNow`!
        let genBefore = await session.currentPresetGeneration
        do {
            let replies = try await session.statesFromNow(timeout: timeout)
            let genAfter = await session.currentPresetGeneration
            guard store.connected, store.session === session, !store.loads.loading, genAfter == genBefore else {
                return RestoreOriginVerifyResult(ok: false, reason: "origin_changed")
            }
            guard store.restore.flags.isMuteConfirmedOn,
                  !store.restore.flags.isCancelled,
                  !store.restore.flags.isUnmuteAborted else {
                return RestoreOriginVerifyResult(ok: false, reason: "state_changed")
            }
            // Check unanimity across ALL observed replies FIRST (never apply conflicting replies!).
            let anyDirty = replies.contains(where: \.dirty)
            let presetIndices = Set(replies.map(\.presetIndex))
            let dirtyFlags = Set(replies.map(\.dirty))
            if presetIndices.count > 1 || dirtyFlags.count > 1 {
                if anyDirty { store.dirty = true }
                return RestoreOriginVerifyResult(ok: false, reason: "state_unconfirmed")
            }
            guard let agreed = replies.first else {
                return RestoreOriginVerifyResult(ok: false, reason: "state_unconfirmed")
            }
            if agreed.presetIndex + 1 != originPreset {
                let preserveDirty = store.dirtyForPrompt || agreed.dirty
                _ = await store.applyState(agreed, presetLoad: false, reload: false)
                if preserveDirty { store.dirty = true }
                return RestoreOriginVerifyResult(ok: false, reason: "origin_changed")
            }
            if agreed.dirty || store.dirtyForPrompt {
                store.dirty = true
                return RestoreOriginVerifyResult(ok: false, reason: "dirty")
            }
            return RestoreOriginVerifyResult(ok: true)
        } catch {
            return RestoreOriginVerifyResult(ok: false, reason: "state_unconfirmed")
        }
    }

    func deleteAndVerifyEmptyPreset(_ number: Int, timeout: TimeInterval) async -> RestoreDeleteEmptyResult {
        await deleteAndVerifyOnMain(number, timeout: timeout)
    }

    @MainActor
    private func deleteAndVerifyOnMain(_ number: Int, timeout: TimeInterval) async -> RestoreDeleteEmptyResult {
        guard let store, store.connected, store.session === session else {
            return RestoreDeleteEmptyResult(ok: false, error: "Pedal disconnected.")
        }
        let index = number - 1
        guard (0..<64).contains(index) else {
            return RestoreDeleteEmptyResult(ok: false, error: "Invalid preset slot \(number).")
        }
        guard store.restore.flags.isMuteConfirmedOn,
              !store.monitor.pending.contains(.outputs),
              store.monitor.reportedOutputsRaw == 1 else {
            return RestoreDeleteEmptyResult(ok: false, aborted: true, error: "Mute Guitar Output left confirmed ON before deleting Preset \(number).")
        }
        guard !store.dirtyForPrompt, store.state?.dirty != true else {
            return RestoreDeleteEmptyResult(ok: false, aborted: true, error: "Unsaved edits present before deleting Preset \(number).")
        }
        guard !store.restore.flags.isCancelled, !store.restore.flags.isUnmuteAborted, !store.restore.flags.isExternalPresetChanged else {
            return RestoreDeleteEmptyResult(ok: false, aborted: true, sentDelete: false, error: "Restore cancelled before deleting Preset \(number).")
        }

        // Round-3 P0 (2): Never suppress external dirty cancellation during type-50 delete!
        store.restore.applyingPreset = false
        let change = store.changeBegins()
        store.usage = nil
        let load = (index == store.presetIndex) ? store.shiftBegins() : nil

        let answer: Bool?
        do {
            answer = try await session.deletePreset(index: index)
        } catch TransportError.otherAnswer {
            answer = nil
        } catch TransportError.notSent, TransportError.presetChanged {
            // Frame never reached the pedal -> report `sentDelete: false`!
            store.changeUnsure(change)
            if let load { store.loads.cancelPreservingCurrent(load) }
            return RestoreDeleteEmptyResult(ok: false, aborted: true, sentDelete: false, error: "Delete of Preset \(number) was cancelled before reaching the pedal.")
        } catch TransportError.cancelledAfterSubmission {
            // Round-3 P0 (1): Submitted before cancellation — pedal MAY have deleted it!
            store.changeUnsure(change)
            if let load { store.reorder.knowledge.readFailed() }
            return RestoreDeleteEmptyResult(ok: false, aborted: true, sentDelete: true, error: "Delete of Preset \(number) was cancelled after submission; pedal state must be re-synced.")
        } catch {
            store.changeUnsure(change)
            if let load { _ = await store.shiftEnds(load) }
            return RestoreDeleteEmptyResult(ok: false, sentDelete: true, error: "Could not delete Preset \(number): \(error)")
        }

        if answer == false {
            store.changeUnsure(change)
            if let load { _ = await store.shiftEnds(load) }
            return RestoreDeleteEmptyResult(ok: false, sentDelete: true, error: "The pedal refused to delete Preset \(number).")
        }

        // Re-read fresh metadata list and verify that its entry is an empty one!
        let listed = await store.readTheList()
        if let load { _ = await store.shiftEnds(load) }
        guard store.connected, store.session === session else {
            return RestoreDeleteEmptyResult(ok: false, sentDelete: true, error: "Pedal disconnected while verifying empty Preset \(number).")
        }
        guard listed else {
            return RestoreDeleteEmptyResult(ok: false, sentDelete: true, error: "Could not read fresh metadata list after deleting Preset \(number).")
        }
        let verifiedEmpty = store.presetIsEmpty(index)
        return RestoreDeleteEmptyResult(
            ok: verifiedEmpty,
            verifiedEmpty: verifiedEmpty,
            sentDelete: true,
            error: verifiedEmpty ? nil : "Preset \(number) is not empty in the preset list the pedal sent after the delete."
        )
    }

    func applyPresetPlan(
        slotNum: Int,
        plan: PresetImportPlan,
        applyCabMic: Bool,
        applyExpression: Bool,
        expectedGeneration: UInt64?
    ) async -> RestoreApplyResult {
        let res = await applyPresetPlanOnMain(
            slotNum: slotNum,
            plan: plan,
            applyCabMic: applyCabMic,
            applyExpression: applyExpression,
            expectedGeneration: expectedGeneration
        )
        await MainActor.run {
            store?.restore.testOnApplyPlanExit?(store?.restore.applyingPreset ?? false)
        }
        return res
    }

    @MainActor
    private func applyPresetPlanOnMain(
        slotNum: Int,
        plan: PresetImportPlan,
        applyCabMic: Bool,
        applyExpression: Bool,
        expectedGeneration: UInt64?
    ) async -> RestoreApplyResult {
        guard let store else { return RestoreApplyResult(ok: false, aborted: "disconnected", error: "Pedal disconnected.") }
        let index = slotNum - 1
        guard store.connected, store.session === session else {
            return RestoreApplyResult(ok: false, aborted: "disconnected", error: "Pedal disconnected.")
        }
        guard store.state?.presetIndex == index else {
            return RestoreApplyResult(ok: false, aborted: "preset-switched", error: "Preset target changed before applying Preset \(slotNum).")
        }

        let liveGen = await session.currentPresetGeneration
        if let expectedGeneration, liveGen != expectedGeneration {
            return RestoreApplyResult(ok: false, aborted: "preset-switched", error: "Preset generation changed before applying Preset \(slotNum).")
        }
        let generation = expectedGeneration ?? liveGen
        let settle = Duration.milliseconds(store.restore.settleMs)
        store.restore.applyingPreset = true
        // Delta Fix 4: ALWAYS clear `applyingPreset = false` on EVERY exit of `applyPresetPlanOnMain`
        // (never leak `applyingPreset == true` across function boundaries into Save or skipped-Save paths!).
        defer { store.restore.applyingPreset = false }

        // Synchronous @MainActor guard (ZERO await) called immediately before every write AND after every actor hop!
        func syncAbortReason() -> String? {
            guard store.connected, store.session === session else { return "disconnected" }
            if store.restore.flags.isUnmuteAborted || store.restore.flags.isCancelled { return "cancelled" }
            if store.restore.flags.isExternalPresetChanged { return "preset-switched" }
            guard store.restore.flags.isMuteConfirmedOn,
                  !store.monitor.pending.contains(.outputs),
                  store.monitor.reportedOutputsRaw == 1 else { return "mute-lost" }
            guard store.state?.presetIndex == index, !store.loads.loading else { return "preset-switched" }
            return nil
        }

        func abortReason() async -> String? {
            if let r = syncAbortReason() { return r }
            guard await session.currentPresetGeneration == generation else { return "preset-switched" }
            // Re-check synchronously AFTER the actor hop so cancel/mute-loss during the hop can NEVER leak!
            return syncAbortReason()
        }

        if let reason = await abortReason() {
            return RestoreApplyResult(ok: false, aborted: reason, error: "Restore apply stopped (\(reason)).")
        }

        // Cancel any delayed post-enable FX reads so nothing fires behind our back.
        store.enableReads.values.forEach { $0.cancel() }
        store.enableReads = [:]

        var failedSteps: [String] = []
        func sendStep(_ label: String, _ op: () async -> Bool) async -> Bool {
            if syncAbortReason() != nil { return false }
            let ok = await op()
            if !ok { failedSteps.append(label) }
            return ok
        }

        // 1. Amp knobs (all 5)
        for knob in AmpKnob.allCases {
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at amp \(knob.rawValue) (\(r)).") }
            if let raw = plan.ampRaw[knob] {
                store.amp[knob] = raw
                _ = await sendStep("Amp \(knob.rawValue)") { await session.setAmp(knob, raw, expectedGeneration: generation) }
            }
        }

        // 2. Capture volume + slot/bypass
        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at capture volume (\(r)).") }
        store.captureVolumeDb = Capture.rawToDb(plan.captureVolumeRaw)
        _ = await sendStep("Capture volume") { await session.setCaptureVolume(raw: plan.captureVolumeRaw, expectedGeneration: generation) }

        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at capture (\(r)).") }
        switch plan.capture {
        case .bypass:
            store.captureOn = false
            _ = await sendStep("Capture bypass") { await session.bypassCapture(expectedGeneration: generation) }
        case .selectSlot(let slot, let name):
            store.captureOn = true; store.captureSlot = slot; store.captureFromLibrary = false; store.captureName = name
            _ = await sendStep("Capture slot \(slot)") { await session.selectCapture(slot: slot, expectedGeneration: generation) }
        case .missing:
            if plan.missingCapturePolicy == .bypass {
                store.captureOn = false
                _ = await sendStep("Capture off (missing)") { await session.bypassCapture(expectedGeneration: generation) }
            }
        }

        // 3. Gate on/off + reduction raw
        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at gate (\(r)).") }
        store.gateOn = plan.gateOn
        _ = await sendStep("Gate on/off") { await session.setGate(on: plan.gateOn, expectedGeneration: generation) }

        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at gate reduction (\(r)).") }
        store.gate = GateReduction(raw: plan.gateReductionRaw)
        _ = await sendStep("Gate reduction") { await session.setGateReduction(raw: plan.gateReductionRaw, expectedGeneration: generation) }

        // 4. Cab slot/bypass + tone (+ optional factory cab mic/pos ONLY when applyCabMic is true!)
        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab (\(r)).") }
        switch plan.cab {
        case .bypass:
            let cabSelected = await sendStep("Cab bypass") { await session.selectCab(slot: 0, expectedGeneration: generation) }
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab tone (\(r)).") }
            if cabSelected {
                store.cab.on = false; store.cab.slot = 0; store.cab.fromLibrary = false; store.cab.known = []
                if plan.applyCabTone {
                    _ = await sendStep("Cab level") { await session.setCabLevel(normalized: plan.cabLevelNorm, expectedGeneration: generation) }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab HPF (\(r)).") }
                    _ = await sendStep("Cab high pass") { await session.setCabHighPass(normalized: plan.cabHighPassNorm, expectedGeneration: generation) }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab LPF (\(r)).") }
                    _ = await sendStep("Cab low pass") { await session.setCabLowPass(normalized: plan.cabLowPassNorm, expectedGeneration: generation) }
                }
            }
        case .selectSlot(let slot, let name, let mic, let position, let isFactory):
            let cabSelected = await sendStep("Cab slot \(slot)") { await session.selectCab(slot: slot, expectedGeneration: generation) }
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab tone (\(r)).") }
            if cabSelected {
                store.cab.on = true; store.cab.slot = slot; store.cab.fromLibrary = false; store.cab.name = name; store.cab.known = []
                try? await Task.sleep(for: settle)
                if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab tone (\(r)).") }
                if plan.applyCabTone {   // unread in the file: the pedal keeps its own level and filters
                    _ = await sendStep("Cab level") { await session.setCabLevel(normalized: plan.cabLevelNorm, expectedGeneration: generation) }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab HPF (\(r)).") }
                    _ = await sendStep("Cab high pass") { await session.setCabHighPass(normalized: plan.cabHighPassNorm, expectedGeneration: generation) }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab LPF (\(r)).") }
                    _ = await sendStep("Cab low pass") { await session.setCabLowPass(normalized: plan.cabLowPassNorm, expectedGeneration: generation) }
                }

                // Optional factory cab mic/pos write ONLY if user opted in (`applyCabMic == true`):
                // Round-3 P1 (6): Require a FRESH metadata list read + correlated post-write cab identity read-back
                // BEFORE any persistent mic write (matching the shared cab slot path)!
                if applyCabMic, isFactory, let mic, let pos = position {
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped before cab mic check (\(r)).") }
                    let listed = await store.readTheList()
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped after metadata refresh before cab mic check (\(r)).") }
                    guard listed else {
                        failedSteps.append("Cab mic/position (fresh metadata read failed)")
                        return RestoreApplyResult(ok: false, failedSteps: failedSteps, error: "Could not read fresh metadata list before verifying cab slot \(slot); skipped persistent mic write.")
                    }
                    let slotCabName = (store.metadata?.irNames.indices.contains(slot - 1) == true) ? store.metadata?.irNames[slot - 1] : nil
                    guard RestorePlan.sameName(slotCabName, name) else {
                        failedSteps.append("Cab mic/position (slot \(slot) does not match \(name))")
                        return RestoreApplyResult(ok: false, failedSteps: failedSteps, error: "Cab slot \(slot) holds “\(slotCabName ?? "(empty)")” instead of “\(name)”; skipped persistent mic write.")
                    }
                    guard let currentCab = await fetchFreshCabSettings(store: store, slot: slot, expectedCabName: name) else {
                        failedSteps.append("Cab mic/position (could not verify current cab identity)")
                        return RestoreApplyResult(ok: false, failedSteps: failedSteps, error: "Could not verify current cab identity for “\(name)” on slot \(slot); skipped persistent mic write.")
                    }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped before cab mic write (\(r)).") }
                    let alreadyMatches = RestorePlan.sameName(currentCab.mic, mic) && currentCab.position == pos
                    if !alreadyMatches {
                        let micRes = await writeAndConfirmCabMic(store: store, slot: slot, cabName: name, mic: mic, position: pos)
                        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped after cab mic write (\(r)).") }
                        if !micRes.ok {
                            failedSteps.append("Cab mic/position (\(micRes.error ?? "failed"))")
                            return RestoreApplyResult(ok: false, failedSteps: failedSteps, error: micRes.error ?? "Cab mic/position write failed.")
                        }
                    }
                }
            }
        case .missing:
            if plan.missingCabPolicy == .bypass {
                let cabOff = await sendStep("Cab off (missing)") { await session.selectCab(slot: 0, expectedGeneration: generation) }
                if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at cab (\(r)).") }
                if cabOff { store.cab.on = false; store.cab.slot = 0; store.cab.fromLibrary = false; store.cab.known = [] }
            }
        }

        // 5. Effects (all 5 slots; ZERO type-137 reads for bypassed FX; skip unknown newer FX)
        for slot in Slot.allCases {
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at \(slot.title) (\(r)).") }
            guard let action = plan.effects[slot] else { continue }
            switch action {
            case .empty:
                var b = store.blocks[slot] ?? PedalStore.Block(model: nil, on: false)
                b.on = false
                store.blocks[slot] = b
                _ = await sendStep("\(slot.title) off") { await session.setFX(slot, on: false, expectedGeneration: generation) }
            case .skipNewer:
                break
            case .apply(let model, let on, let unread, let wireFloats, let uiValues):
                if !on, store.blocks[slot]?.on == true {
                    _ = await sendStep("\(slot.title) off") { await session.setFX(slot, on: false, expectedGeneration: generation) }
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at \(slot.title) (\(r)).") }
                }

                let modelChanged = store.blocks[slot]?.model?.id != model.id || store.blocks[slot]?.unknownId != nil
                var modelWriteOk = true
                if modelChanged {
                    modelWriteOk = await sendStep("\(slot.title) model \(model.name)") { await session.setFXModel(slot, model, expectedGeneration: generation) }
                    try? await Task.sleep(for: settle)
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at \(slot.title) params (\(r)).") }
                }

                // NEVER write params for bypassed unread FX slots (or when model write failed)!
                if modelWriteOk && !unread {
                    let sortedParams = model.params.sorted { $0.wireIndex < $1.wireIndex }
                    for p in sortedParams {
                        if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at \(slot.title) \(p.name) (\(r)).") }
                        let norm: Float = p.wireIndex < wireFloats.count
                            ? wireFloats[p.wireIndex]
                            : FXParams.normalized(p.defaultValue, meta: p.meta)
                        _ = await sendStep("\(slot.title) \(p.name)") {
                            await session.setFXParam(slot, index: p.wireIndex, normalized: norm, expectedGeneration: generation)
                        }
                    }
                }

                if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at \(slot.title) on/off (\(r)).") }
                if modelWriteOk {
                    _ = await sendStep("\(slot.title) \(on ? "on" : "off")") { await session.setFX(slot, on: on, expectedGeneration: generation) }
                }
                var b = PedalStore.Block(model: model, on: on, values: uiValues, unknownId: nil, preset: index)
                b.loaded = false
                b.fromSaved = false
                store.blocks[slot] = b
            }
        }

        // 6. Tempo
        if plan.applyTempo {
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at tempo (\(r)).") }
            if store.tempo23 {
                if !store.hasTempo(plan.tempoBpm) {
                    let hadFailed = store.live.edits.failed.contains("tempo")
                    store.setTempo(plan.tempoBpm, live: false)
                    await store.flushTempo()
                    if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at tempo (\(r)).") }
                    if (store.live.edits.failed.contains("tempo") && !hadFailed) || store.live.edits.open("tempo") {
                        failedSteps.append("Tempo")
                    }
                }
            } else {
                store.presetTempo = plan.tempoBpm
                store.pedalPlays(plan.tempoBpm)
                _ = await sendStep("Tempo") { await session.setTempo(bpm: plan.tempoBpm, live: false, expectedGeneration: generation) }
            }
        }

        // 7. Expression assignments (ONLY when user opted in!)
        if applyExpression, let exp = plan.expression {
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped at expression (\(r)).") }
            do {
                let ok = try await session.saveExpression(index: index, exp, expectedGeneration: generation)
                if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped after expression (\(r)).") }
                if ok {
                    store.expression = exp
                    store.expressionPreset = index
                } else {
                    failedSteps.append("Expression assignments")
                }
            } catch TransportError.presetChanged {
                return RestoreApplyResult(ok: false, aborted: "preset-switched", failedSteps: failedSteps, error: "Preset changed during expression write.")
            } catch {
                failedSteps.append("Expression assignments")
            }
        }

        // Wait for queued BLE writes to drain before Save
        let drainEnd = Date().addingTimeInterval(3.0)
        while Date() < drainEnd {
            if let r = await abortReason() { return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped waiting for writes (\(r)).") }
            let busy = await session.isBusy
            if !busy && !store.live.edits.waiting && !store.tempoBusy { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        // Flush all pedal-side `type-115(true)` echoes from our own apply writes in strict FIFO order via a
        // fresh read-only type-65 -> type-66 round-trip (which also re-confirms Mute Guitar Output == 1!)
        // followed by an explicit FIFO causal event fence BEFORE `defer` clears `applyingPreset = false`!
        // Thus `applyingPreset` is guaranteed `false` throughout `savePresetSlotOnMain` so any standalone
        // `type-115(true)` arriving during Save latches immediately while our own apply echoes NEVER false-abort!
        do {
            let preSaveSettings = try await session.readFreshDeviceSettings(timeout: 2.0)
            guard store.connected, store.session === session else {
                store.dirty = true
                return RestoreApplyResult(ok: false, aborted: "disconnected", failedSteps: failedSteps, error: "Pedal disconnected before Save of Preset \(slotNum).")
            }
            guard preSaveSettings.muteOutputsRaw == 1 else {
                store.dirty = true
                store.restore.flags.setMuteConfirmedOn(false)
                return RestoreApplyResult(ok: false, aborted: "mute-lost", failedSteps: failedSteps, error: "Mute Guitar Output left confirmed ON before Save of Preset \(slotNum).")
            }
        } catch {
            store.dirty = true
            let code = (store.connected && store.session === session) ? "mute-lost" : "disconnected"
            return RestoreApplyResult(ok: false, aborted: code, failedSteps: failedSteps, error: "Could not flush pre-Save state/Mute confirmation for Preset \(slotNum): \(error)")
        }
        let fenceTimeout = store.restore.testEventFenceTimeout ?? .milliseconds(500)
        guard await store.drainSessionEvents(for: session, timeout: fenceTimeout) else {
            // Delta-2 P1 (2): Preserve/mark dirty when pre-Save fence fails (timeout or disconnect) because
            // preset edits were applied and dirty reports may still be queued!
            store.dirty = true
            let code = (store.connected && store.session === session) ? "event-fence-timeout" : "disconnected"
            return RestoreApplyResult(ok: false, aborted: code, failedSteps: failedSteps, error: "Event stream did not drain cleanly before Save of Preset \(slotNum); aborted before Save.")
        }
        if let r = await abortReason() {
            store.dirty = true
            return RestoreApplyResult(ok: false, aborted: r, failedSteps: failedSteps, error: "Stopped before save (\(r)).")
        }
        if store.restore.flags.isExternalDirtyEdit {
            store.dirty = true
            return RestoreApplyResult(ok: false, aborted: "dirty", failedSteps: failedSteps, error: "Hardware edit arrived during apply of Preset \(slotNum).")
        }

        if !failedSteps.isEmpty {
            store.dirty = true
            return RestoreApplyResult(
                ok: false,
                failedSteps: failedSteps,
                pinnedGeneration: generation,
                error: "Apply had \(failedSteps.count) failed step\(failedSteps.count == 1 ? "" : "s"): \(failedSteps.joined(separator: ", "))."
            )
        }
        return RestoreApplyResult(ok: true, pinnedGeneration: generation)
    }

    /// Dedicated type-3 Save for Phase D restore:
    /// - Uses `changeBegins()` / `changeConfirmed()` and `Session.saveForRestore` bound to the ORIGINALLY PINNED
    ///   `expectedGeneration` from apply (NEVER re-sampling `currentPresetGeneration`!).
    /// - Ambiguous save replies MUST preserve `dirty = true` and require fresh metadata list + fresh unanimous state confirmation (`!dirty`)!
    func savePresetSlot(_ number: Int, name rawName: String, timeout: TimeInterval, expectedGeneration: UInt64?) async -> RestoreSaveResult {
        await savePresetSlotOnMain(number, name: rawName, timeout: timeout, expectedGeneration: expectedGeneration)
    }

    @MainActor
    private func savePresetSlotOnMain(
        _ number: Int,
        name rawName: String,
        timeout: TimeInterval,
        expectedGeneration: UInt64?
    ) async -> RestoreSaveResult {
        // Delta Fix 4: Ensure `applyingPreset` is ALWAYS `false` on entry AND on every exit (even early returns)!
        store?.restore.applyingPreset = false
        guard let store, store.connected, store.session === session else {
            return RestoreSaveResult(ok: false, aborted: true, code: "disconnected", error: "Pedal disconnected before saving Preset \(number).")
        }
        defer { store.restore.applyingPreset = false }
        if let hook = store.restore.testHookBeforeSave {
            await hook()
        }
        let index = number - 1
        guard (0..<64).contains(index), store.state?.presetIndex == index else {
            store.dirty = true
            return RestoreSaveResult(ok: false, error: "Active preset changed before saving Preset \(number).")
        }
        guard let pinnedGeneration = expectedGeneration else {
            store.dirty = true
            return RestoreSaveResult(ok: false, error: "Missing pinned preset generation before saving Preset \(number); dirty state preserved.")
        }
        // Verify pinned generation STILL matches without ever re-sampling it!
        let liveGen = await session.currentPresetGeneration
        guard liveGen == pinnedGeneration else {
            store.dirty = true
            return RestoreSaveResult(ok: false, error: "Active preset generation changed before saving Preset \(number); dirty state preserved.")
        }
        // Re-check ALL safety guards SYNCHRONOUSLY right after the actor hop and BEFORE sending type-3 Save!
        guard store.connected, store.session === session,
              store.state?.presetIndex == index, !store.loads.loading,
              store.restore.flags.isMuteConfirmedOn,
              !store.monitor.pending.contains(.outputs),
              store.monitor.reportedOutputsRaw == 1,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted,
              !store.restore.flags.isExternalPresetChanged,
              !store.restore.flags.isExternalDirtyEdit else {
            store.dirty = true
            return RestoreSaveResult(ok: false, error: "Restore safety guard closed before saving Preset \(number); dirty state preserved.")
        }

        let trimmedBase = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmpty = trimmedBase.isEmpty ? "Preset \(number)" : trimmedBase
        let padded = nonEmpty.count >= 4 ? nonEmpty : String((nonEmpty + "    ").prefix(4))
        let finalName = RestorePlan.trimUtf8Bytes(padded, maxBytes: 64)

        // Delta Fix 2: `applyingPreset` is `false` throughout Save so ANY standalone `type-115(true)` OR hardware
        // knob/button edit immediately advances `live.edits.sequence`, latches `isExternalDirtyEdit`, cancels held
        // type-3 Save synchronously, and prevents Save from clearing `store.dirty`!
        let seqBeforeSave = store.live.edits.sequence
        let change = store.changeBegins()
        store.usage = nil

        do {
            let ok = try await session.saveForRestore(index: index, name: finalName, timeout: timeout, expectedGeneration: pinnedGeneration)
            guard store.connected, store.session === session else {
                store.changeUnsure(change, preset: index)
                store.dirty = true
                return RestoreSaveResult(ok: false, aborted: true, code: "disconnected", error: "Pedal disconnected while saving Preset \(number).")
            }
            guard ok else {
                store.changeUnsure(change, preset: index)
                store.dirty = true
                return RestoreSaveResult(ok: false, error: "The pedal refused saving Preset \(number).")
            }
            store.changeConfirmed(change, preset: index, name: finalName)
            // Delta Fix 3: Explicit FIFO causal event fence — fail closed and preserve `dirty = true` on timeout/disconnect!
            guard await store.drainSessionEvents(for: session) else {
                store.dirty = true
                let code = (store.connected && store.session === session) ? "event_fence_timeout" : "disconnected"
                return RestoreSaveResult(ok: false, aborted: true, code: code, error: "Event stream did not drain cleanly after Save of Preset \(number); dirty state preserved.")
            }
            // NEVER unconditionally erase `dirty`: if any external hardware edit (including standalone type-115(true))
            // arrived during Save, preserve `dirty = true` and pause so this slot stays in `pendingSlots` for Resume!
            if store.restore.flags.isExternalDirtyEdit || store.live.edits.sequence != seqBeforeSave {
                store.dirty = true
                return RestoreSaveResult(ok: false, aborted: true, code: "dirty", error: "Hardware edit arrived while saving Preset \(number); dirty state preserved.")
            }
            store.dirty = false
            return RestoreSaveResult(ok: true)
        } catch TransportError.otherAnswer {
            // Ambiguous save reply: MUST preserve dirty state and require fresh list + fresh unanimous clean state!
            store.dirty = true
            store.append("Restore Save: ambiguous answer for Preset \(number); preserving dirty state and reading fresh list + state.")
            let listed = await store.readTheList()
            guard store.connected, store.session === session else {
                return RestoreSaveResult(ok: false, ambiguous: true, aborted: true, code: "disconnected", error: "Pedal disconnected while confirming ambiguous save for Preset \(number).")
            }
            // Round-4 P1 (4) + Round-5 P1: Apply external-edit and sequence checks before ever clearing dirty,
            // AND return `aborted: true, code: "dirty"` so RestoreRunner pauses and preserves this slot in `pendingSlots`!
            if store.restore.flags.isExternalDirtyEdit || store.live.edits.sequence != seqBeforeSave {
                store.dirty = true
                return RestoreSaveResult(
                    ok: false,
                    ambiguous: true,
                    aborted: true,
                    code: "dirty",
                    error: "Hardware edit arrived during ambiguous save for Preset \(number); dirty state preserved."
                )
            }
            if listed, let stored = store.storedName(index), stored == finalName {
                if let replies = try? await session.statesFromNow(timeout: min(4.0, timeout)),
                   store.connected, store.session === session {
                    guard await store.drainSessionEvents(for: session) else {
                        store.dirty = true
                        let code = (store.connected && store.session === session) ? "event_fence_timeout" : "disconnected"
                        return RestoreSaveResult(ok: false, ambiguous: true, aborted: true, code: code, error: "Event stream did not drain cleanly during ambiguous Save of Preset \(number); dirty state preserved.")
                    }
                    if store.restore.flags.isExternalDirtyEdit || store.live.edits.sequence != seqBeforeSave {
                        store.dirty = true
                        return RestoreSaveResult(
                            ok: false,
                            ambiguous: true,
                            aborted: true,
                            code: "dirty",
                            error: "Hardware edit arrived while confirming ambiguous save for Preset \(number); dirty state preserved."
                        )
                    }
                    if Set(replies.map(\.presetIndex)) == [index],
                       Set(replies.map(\.dirty)) == [false] {
                        store.dirty = false
                        return RestoreSaveResult(ok: true)
                    }
                }
            }
            store.dirty = true
            return RestoreSaveResult(
                ok: false,
                ambiguous: true,
                error: "Ambiguous save reply for Preset \(number) could not be confirmed by a fresh list and clean state; dirty state preserved."
            )
        } catch TransportError.presetChanged {
            store.changeUnsure(change, preset: index)
            store.dirty = true
            return RestoreSaveResult(ok: false, aborted: true, code: "preset_changed_on_device", error: "Active preset changed while saving Preset \(number); dirty state preserved.")
        } catch {
            store.changeUnsure(change, preset: index)
            store.dirty = true
            return RestoreSaveResult(ok: false, error: "Could not confirm saving Preset \(number): \(error); dirty state preserved.")
        }
    }

    func reloadAndReadBackPreset(
        _ number: Int,
        timeout: TimeInterval,
        expectCabTone: Bool,
        expectOnFxSlots: [Slot],
        readExpression: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreReadBackResult {
        await reloadAndReadBackOnMain(
            number,
            timeout: timeout,
            expectCabTone: expectCabTone,
            expectOnFxSlots: expectOnFxSlots,
            readExpression: readExpression,
            canSwitch: canSwitch
        )
    }

    @MainActor
    private func reloadAndReadBackOnMain(
        _ number: Int,
        timeout: TimeInterval,
        expectCabTone: Bool,
        expectOnFxSlots: [Slot],
        readExpression: Bool,
        canSwitch: @Sendable () async -> String?
    ) async -> RestoreReadBackResult {
        guard let store else { return RestoreReadBackResult(ok: false, error: "Pedal disconnected.") }
        store.restore.applyingPreset = false
        let index = number - 1

        // 1. Guard BEFORE fresh metadata list read!
        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Reload of Preset \(number) aborted (\(abortCode)).")
        }

        // 2. Read fresh metadata list so preset name verification NEVER uses optimistic cached presetNames!
        let listed = await store.readTheList()
        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Reload of Preset \(number) aborted after metadata refresh (\(abortCode)).")
        }
        guard listed, store.connected, store.session === session else {
            return RestoreReadBackResult(ok: false, error: "Could not read fresh metadata list for Preset \(number).")
        }
        let freshName = store.presetIsEmpty(index) ? "" : (store.storedName(index) ?? "")

        // 3. Reload preset from flash (re-checking switch safety!)
        // Round-3 P1 (6): NEVER accept uncorrelated type-96 cab replies! Only accept explicit post-write correlated `reloadCabToken`.
        var freshFX: [Slot: [Float]] = [:]
        var freshCab: CabSettings? = nil
        var reloadCabToken: Int? = nil
        store.restore.fxCapture = { slot, floats in freshFX[slot] = floats }
        store.restore.cabCapture = { settings, asked in
            if let tok = reloadCabToken, asked == tok {
                freshCab = settings
            }
        }
        defer {
            store.restore.fxCapture = nil
            store.restore.cabCapture = nil
        }

        let wasLoadingBefore = store.loads.loading
        let previousPresetIndex = store.state?.presetIndex
        let load = store.loads.began(expecting: index)
        let readState: StateDump
        do {
            readState = try await session.selectPreset(index: index, timeout: timeout)
            guard store.connected, store.session === session, readState.presetIndex == index else {
                if store.connected, store.session === session, readState.dirty {
                    store.dirty = true
                    store.reorder.knowledge.readFailed()
                    return RestoreReadBackResult(ok: false, aborted: true, code: "dirty", error: "The pedal is on preset \(readState.presetIndex + 1), which has unsaved edits. They were left alone.")
                }
                store.reorder.knowledge.readFailed()
                return RestoreReadBackResult(ok: false, error: "Could not reload Preset \(number) from flash." + (readState.presetIndex == index ? "" : " The pedal is on preset \(readState.presetIndex + 1)."))
            }
            func handleReloadAbort(code: String, message: String, preserveDirty: Bool) -> RestoreReadBackResult {
                if preserveDirty { store.dirty = true }
                if !wasLoadingBefore && readState.presetIndex == previousPresetIndex {
                    store.loads.cancelPreservingCurrent(load)
                } else {
                    store.reorder.knowledge.readFailed()
                }
                return RestoreReadBackResult(ok: false, aborted: true, code: code, error: message)
            }
            if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit || readState.dirty {
                return handleReloadAbort(code: "dirty", message: "Unsaved edits appeared while reloading Preset \(number); preserving dirty edits.", preserveDirty: true)
            }
            if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted {
                return handleReloadAbort(code: "cancelled", message: "Restore cancelled while reloading Preset \(number).", preserveDirty: false)
            }
            if store.restore.flags.isExternalPresetChanged {
                return handleReloadAbort(code: "preset_changed_on_device", message: "Preset changed externally while reloading Preset \(number).", preserveDirty: false)
            }
            if !store.restore.flags.isMuteConfirmedOn || store.monitor.pending.contains(.outputs) || store.monitor.reportedOutputsRaw != 1 {
                return handleReloadAbort(code: "mute_lost", message: "Mute Guitar Output left confirmed ON while reloading Preset \(number).", preserveDirty: false)
            }
            if let abortCode = await canSwitch() {
                let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
                return handleReloadAbort(code: abortCode, message: "Reload of Preset \(number) aborted (\(abortCode)).", preserveDirty: keepDirty)
            }
            if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit || store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted {
                let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
                return handleReloadAbort(code: keepDirty ? "dirty" : "cancelled", message: "Reload of Preset \(number) stopped before applying state.", preserveDirty: keepDirty)
            }
            // Discard any stale pre-switch type-96 / type-138 replies before applying reloaded state.
            freshFX.removeAll()
            freshCab = nil
            _ = await store.applyState(readState, presetLoad: true)
            store.finishLoad(load)
        } catch TransportError.notSent, TransportError.presetChanged {
            let keepDirty = store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit
            if keepDirty { store.dirty = true }
            if !wasLoadingBefore {
                store.loads.cancelPreservingCurrent(load)
            } else {
                store.reorder.knowledge.readFailed()
            }
            return RestoreReadBackResult(ok: false, aborted: true, code: keepDirty ? "dirty" : "cancelled", error: "Reload of Preset \(number) cancelled before delivery.")
        } catch TransportError.cancelledAfterSubmission {
            if store.dirtyForPrompt || store.state?.dirty == true || store.restore.flags.isExternalDirtyEdit { store.dirty = true }
            store.reorder.knowledge.readFailed()
            return RestoreReadBackResult(ok: false, aborted: true, code: "cancelled_after_submit", error: "Reload of Preset \(number) cancelled after submission; pedal state must be re-synced.")
        } catch {
            store.reorder.knowledge.readFailed()
            if let no = error as? PresetRefused, let edits = await store.unsavedAfterRefusal(no, session: session, timeout: timeout) {
                store.append("Restore reload of preset \(number) failed: \(no)")
                return RestoreReadBackResult(ok: false, aborted: true, code: edits.code, error: "\(no) \(edits.reason)")
            }
            return RestoreReadBackResult(ok: false, error: "Could not reload Preset \(number) after saving: \(error)")
        }

        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Read-back of Preset \(number) aborted (\(abortCode)).")
        }

        // 4. ALWAYS request a fresh post-write correlated cab refresh (type 95 -> 96, requireWriteComplete: true)
        // when cab is on & slot-based (NEVER relying on an earlier uncorrelated type-96 reply!).
        if expectCabTone && readState.cabOn && !readState.cabFromLibrary && readState.cabSlot > 0 {
            freshCab = nil
            store.restore.nextCabAskedToken += 1
            let tok = store.restore.nextCabAskedToken
            reloadCabToken = tok
            await session.refreshCab(slot: readState.cabSlot, asked: tok, requireWriteComplete: true)
            let cabDeadline = Date().addingTimeInterval(min(2.0, timeout))
            while freshCab == nil && Date() < cabDeadline {
                guard store.connected, store.session === session else { break }
                if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted || store.restore.flags.isExternalPresetChanged || store.restore.flags.isExternalDirtyEdit || !store.restore.flags.isMuteConfirmedOn { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Read-back of Preset \(number) aborted (\(abortCode)).")
        }

        // 5. Fresh FX params ONLY for switched-ON known FX slots (ZERO type-137 reads for bypassed FX!)
        let activeToWait = expectOnFxSlots.filter { readState.fx[$0.rawValue]?.on == true }
        if !activeToWait.isEmpty {
            let fxDeadline = Date().addingTimeInterval(min(3.0, timeout))
            while Date() < fxDeadline {
                guard store.connected, store.session === session else { break }
                if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted || !store.restore.flags.isMuteConfirmedOn { break }
                let allReceived = activeToWait.allSatisfy { freshFX[$0] != nil }
                let reads = await session.fxReads
                if allReceived && reads.pending == nil && reads.queued.isEmpty && !reads.draining { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
            let stillMissing = activeToWait.filter { freshFX[$0] == nil }
            if !stillMissing.isEmpty, store.connected, store.session === session, !store.effectReadsStopped {
                await session.readFXParams(stillMissing, replacing: false, asked: store.live.edits.asked())
                let fxDeadline2 = Date().addingTimeInterval(min(2.0, timeout))
                while Date() < fxDeadline2 {
                    guard store.connected, store.session === session else { break }
                    if activeToWait.allSatisfy({ freshFX[$0] != nil }) { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        }
        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Read-back of Preset \(number) aborted (\(abortCode)).")
        }

        // 6. Fresh expression assignments ONLY if opted in
        var freshExp: ExpressionAssignments? = nil
        var expFresh = false
        if readExpression {
            if let exp = try? await session.readExpression(index: index),
               store.connected, store.session === session {
                store.expression = exp
                store.expressionPreset = index
                freshExp = exp
                expFresh = true
            }
        }
        if let abortCode = await canSwitch() {
            return RestoreReadBackResult(ok: false, aborted: true, code: abortCode, error: "Read-back of Preset \(number) aborted (\(abortCode)).")
        }

        var actualState = readState
        if let hook = store.restore.testHookMismatchOnce, hook.slot == number {
            store.restore.testHookMismatchOnce = nil
            actualState.gain = (actualState.gain + hook.ampGainDelta) % 256
        }
        if let hook = store.restore.testHookMismatchAlways, hook.slot == number {
            actualState.gain = (actualState.gain + hook.ampGainDelta) % 256
        }

        let actual = RestoreActualPreset(
            name: freshName,
            state: actualState,
            cab: freshCab,
            activeFXWireFloats: freshFX,
            tempo: store.presetTempo ?? actualState.tempo,
            expression: freshExp,
            expressionFresh: expFresh,
            cabRelinkedFromUnlinked: false
        )
        return RestoreReadBackResult(ok: true, actual: actual)
    }

    func restoreCaptureSlot(slot: Int, name: String, hash: String?) async -> RestoreSharedSlotResult {
        await restoreCaptureSlotOnMain(slot: slot, name: name, hash: hash)
    }

    @MainActor
    private func restoreCaptureSlotOnMain(slot: Int, name: String, hash: String?) async -> RestoreSharedSlotResult {
        guard let store, store.connected, store.session === session else {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Pedal disconnected.")
        }
        guard store.restore.flags.isMuteConfirmedOn,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted else {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Restore stopped before capture slot \(slot).")
        }
        let lib = await store.ensureLibrary()
        let factory = lib?.factoryCaptures ?? []
        let user = lib?.userCaptures ?? []
        let hit: (factory: Bool, index: Int, name: String)? = {
            if let h = hash {
                if let f = factory.first(where: { RestorePlan.normalizeHash($0.hash) == h }) { return (true, f.index, f.name) }
                if let u = user.first(where: { RestorePlan.normalizeHash($0.hash) == h }) { return (false, u.index, u.name) }
            }
            if let f = factory.first(where: { RestorePlan.sameName($0.name, name) }) { return (true, f.index, f.name) }
            if let u = user.first(where: { RestorePlan.sameName($0.name, name) }) { return (false, u.index, u.name) }
            return nil
        }()
        guard let hit else {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Capture “\(name)” is not in the pedal library.")
        }
        guard store.connected, store.session === session,
              store.restore.flags.isMuteConfirmedOn,
              !store.monitor.pending.contains(.outputs),
              store.monitor.reportedOutputsRaw == 1,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted,
              !store.restore.flags.isExternalPresetChanged else {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Restore stopped or Mute ON lost before capture slot \(slot) write.")
        }
        do {
            let ok = try await session.loadLibraryCapture(slot: slot, factory: hit.factory, index: hit.index, name: hit.name)
            guard ok, store.connected, store.session === session else {
                return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "The pedal refused loading capture “\(name)” into slot \(slot).")
            }
            let listed = await store.readTheList()
            guard listed else {
                return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Could not read fresh metadata list to confirm capture slot \(slot).")
            }
            let cur = (store.metadata?.captureNames.indices.contains(slot - 1) == true) ? store.metadata?.captureNames[slot - 1] : nil
            let matched = RestorePlan.sameName(cur, hit.name)
            return RestoreSharedSlotResult(
                kind: .capture,
                slot: slot,
                name: name,
                ok: matched,
                error: matched ? nil : "Capture slot \(slot) did not confirm “\(hit.name)” in fresh metadata list."
            )
        } catch {
            return RestoreSharedSlotResult(kind: .capture, slot: slot, name: name, ok: false, error: "Could not load capture “\(name)” into slot \(slot): \(error)")
        }
    }

    func restoreCabSlot(slot: Int, name: String, isFactory: Bool, mic: String?, position: Int?) async -> RestoreSharedSlotResult {
        await restoreCabSlotOnMain(slot: slot, name: name, isFactory: isFactory, mic: mic, position: position)
    }

    @MainActor
    private func restoreCabSlotOnMain(slot: Int, name: String, isFactory: Bool, mic: String?, position: Int?) async -> RestoreSharedSlotResult {
        guard let store, store.connected, store.session === session else {
            return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Pedal disconnected.")
        }
        guard store.restore.flags.isMuteConfirmedOn,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted else {
            return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Restore stopped before cab slot \(slot).")
        }

        let curName = (store.metadata?.irNames.indices.contains(slot - 1) == true) ? store.metadata?.irNames[slot - 1] : nil
        if !RestorePlan.sameName(curName, name) {
            let lib = await store.ensureLibrary()
            let hit: (factory: Bool, index: Int, name: String)? = {
                if let f = lib?.factoryIRs.first(where: { RestorePlan.sameName($0.name, name) }) { return (true, f.index, f.name) }
                if let u = lib?.userIRs.first(where: { RestorePlan.sameName($0.name, name) }) { return (false, u.index, u.name) }
                return nil
            }()
            guard let hit else {
                return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Cab / IR “\(name)” is not in the pedal library.")
            }
            guard store.connected, store.session === session,
                  store.restore.flags.isMuteConfirmedOn,
                  !store.monitor.pending.contains(.outputs),
                  store.monitor.reportedOutputsRaw == 1,
                  !store.restore.flags.isCancelled,
                  !store.restore.flags.isUnmuteAborted,
                  !store.restore.flags.isExternalPresetChanged else {
                return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Restore stopped or Mute ON lost before cab slot \(slot) write.")
            }
            do {
                let ok = try await session.loadLibraryCab(slot: slot, factory: hit.factory, index: hit.index, name: hit.name)
                guard ok, store.connected, store.session === session else {
                    return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "The pedal refused loading cab “\(name)” into slot \(slot).")
                }
                let listed = await store.readTheList()
                guard listed else {
                    return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Could not read fresh metadata list to confirm cab slot \(slot).")
                }
                let updated = (store.metadata?.irNames.indices.contains(slot - 1) == true) ? store.metadata?.irNames[slot - 1] : nil
                guard RestorePlan.sameName(updated, hit.name) else {
                    return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Cab slot \(slot) did not confirm “\(hit.name)” in fresh metadata list.")
                }
            } catch {
                return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: "Could not load cab “\(name)” into slot \(slot): \(error)")
            }
        }

        if isFactory, let mic, let pos = position {
            // Round-2 P1 (7): Require a SUCCESSFUL fresh metadata read + correlated post-write type-96 cab identity
            // BEFORE any persistent shared mic write! Missing/failed metadata or stale/wrong-cab reply fails closed!
            let listed = await store.readTheList()
            guard listed, store.connected, store.session === session else {
                return RestoreSharedSlotResult(
                    kind: .cab,
                    slot: slot,
                    name: name,
                    ok: false,
                    error: "Could not read fresh metadata list before verifying cab slot \(slot); skipped persistent mic/position write."
                )
            }
            let slotCabName = (store.metadata?.irNames.indices.contains(slot - 1) == true) ? store.metadata?.irNames[slot - 1] : nil
            guard RestorePlan.sameName(slotCabName, name) else {
                return RestoreSharedSlotResult(
                    kind: .cab,
                    slot: slot,
                    name: name,
                    ok: false,
                    error: "Cab slot \(slot) holds “\(slotCabName ?? "(empty)")” instead of “\(name)”; skipped persistent mic/position write."
                )
            }
            guard let currentCab = await fetchFreshCabSettings(store: store, slot: slot, expectedCabName: name) else {
                return RestoreSharedSlotResult(
                    kind: .cab,
                    slot: slot,
                    name: name,
                    ok: false,
                    error: "Could not verify current cab identity for “\(name)” on slot \(slot) via fresh post-write read-back; skipped persistent mic/position write."
                )
            }
            let alreadyMatches = RestorePlan.sameName(currentCab.mic, mic) && currentCab.position == pos
            if !alreadyMatches {
                let micRes = await writeAndConfirmCabMic(store: store, slot: slot, cabName: name, mic: mic, position: pos)
                if !micRes.ok {
                    return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: false, error: micRes.error ?? "Could not confirm cab mic/position on slot \(slot).")
                }
            }
        }

        return RestoreSharedSlotResult(kind: .cab, slot: slot, name: name, ok: true)
    }

    /// Requests a fresh type-95 -> type-96 cab refresh strictly AFTER type-95 transmission completes
    /// (`requireWriteComplete: true`), correlated by a unique `asked` token, and verifies expected cab
    /// identity (`name` must match `expectedCabName` non-emptily when provided!).
    /// Stale pre-write same-name replies AND unrelated/wrong-cab replies are strictly rejected!
    @MainActor
    private func fetchFreshCabSettings(store: PedalStore, slot: Int, expectedCabName: String?) async -> CabSettings? {
        store.restore.nextCabAskedToken += 1
        let askedToken = store.restore.nextCabAskedToken
        var matchedCab: CabSettings? = nil
        var wrongIdentity = false
        let prevCapture = store.restore.cabCapture
        store.restore.cabCapture = { settings, asked in
            // Strictly require the exact correlation token from this post-write refreshCab request!
            guard asked == askedToken else { return }
            if let expectedCabName {
                guard !settings.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      RestorePlan.sameName(settings.name, expectedCabName) else {
                    wrongIdentity = true
                    return
                }
            }
            matchedCab = settings
        }
        defer { store.restore.cabCapture = prevCapture }
        await session.refreshCab(slot: slot, asked: askedToken, requireWriteComplete: true)
        let deadline = Date().addingTimeInterval(1.6)
        while matchedCab == nil && !wrongIdentity && Date() < deadline {
            guard store.connected, store.session === session else { break }
            if store.restore.flags.isCancelled || store.restore.flags.isUnmuteAborted || store.restore.flags.isExternalPresetChanged || store.restore.flags.isExternalDirtyEdit || !store.restore.flags.isMuteConfirmedOn { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return wrongIdentity ? nil : matchedCab
    }

    /// Writes factory cab mic/position (type 94 field 3), checks its `Bool` return value,
    /// re-checks live Mute ON + !cancelled AFTER every await, verifies slot identity, and confirms
    /// via a fresh correlated type-96 read-back requiring matching cab identity + mic + position!
    @MainActor
    private func writeAndConfirmCabMic(
        store: PedalStore,
        slot: Int,
        cabName: String,
        mic: String,
        position: Int
    ) async -> (ok: Bool, error: String?) {
        func syncMicGuard() -> Bool {
            store.connected && store.session === session
                && store.restore.flags.isMuteConfirmedOn
                && !store.monitor.pending.contains(.outputs)
                && store.monitor.reportedOutputsRaw == 1
                && !store.restore.flags.isCancelled
                && !store.restore.flags.isUnmuteAborted
                && !store.restore.flags.isExternalPresetChanged
                && !store.restore.flags.isExternalDirtyEdit
        }
        guard syncMicGuard() else {
            return (false, "Mute Guitar Output ON was lost or restore was cancelled before cab mic write.")
        }
        // Round-3 P1 (6): Always require a FRESH metadata list read before any persistent cab mic write!
        let listed = await store.readTheList()
        guard listed, syncMicGuard() else {
            return (false, "Could not confirm fresh metadata list before persistent cab mic write for “\(cabName)”.")
        }
        let slotCabName = (store.metadata?.irNames.indices.contains(slot - 1) == true) ? store.metadata?.irNames[slot - 1] : nil
        guard RestorePlan.sameName(slotCabName, cabName) else {
            return (false, "Cab slot \(slot) does not match “\(cabName)”; refused persistent mic write.")
        }
        let lib = await store.ensureLibrary()
        // Re-check ALL safety guards SYNCHRONOUSLY right after `await ensureLibrary()`!
        guard syncMicGuard() else {
            return (false, "Mute Guitar Output ON was lost or restore was cancelled after library lookup before cab mic write.")
        }
        guard let libIdx = lib?.factoryIRs.first(where: { RestorePlan.sameName($0.name, cabName) })?.index else {
            return (false, "Could not find factory cab “\(cabName)” in pedal library to set mic/position.")
        }
        let writeOk = await session.setCabMic(libraryIndex: libIdx, cabName: cabName, mic: mic, position: position)
        guard writeOk else {
            return (false, "Cab mic/position write failed for “\(cabName)” (\(mic) pos \(position)).")
        }
        guard syncMicGuard() else {
            return (false, "Mute Guitar Output ON was lost immediately after cab mic write.")
        }
        guard let confirmed = await fetchFreshCabSettings(store: store, slot: slot, expectedCabName: cabName) else {
            return (false, "Cab mic/position could not be confirmed by fresh correlated read-back for “\(cabName)”.")
        }
        guard RestorePlan.sameName(confirmed.name, cabName),
              RestorePlan.sameName(confirmed.mic, mic),
              confirmed.position == position else {
            return (false, "Cab mic/position read back as \(confirmed.name) / \(confirmed.mic ?? "?") pos \(confirmed.position.map(String.init) ?? "?") (expected \(cabName) / \(mic) pos \(position)).")
        }
        return (true, nil)
    }

    func assignFootswitch(label: String, presetNumber: Int) async -> RestoreFootswitchResult {
        await assignFootswitchOnMain(label: label, presetNumber: presetNumber)
    }

    @MainActor
    private func assignFootswitchOnMain(label: String, presetNumber: Int) async -> RestoreFootswitchResult {
        guard let store, store.connected, store.session === session else {
            return RestoreFootswitchResult(label: label, preset: presetNumber, ok: false, error: "Pedal disconnected.")
        }
        guard let slot = FootswitchSlot.allCases.first(where: { $0.label == label }),
              (1...64).contains(presetNumber) else {
            return RestoreFootswitchResult(label: label, preset: presetNumber, ok: false, error: "Invalid footswitch \(label) or preset \(presetNumber).")
        }
        guard store.restore.flags.isMuteConfirmedOn,
              !store.restore.flags.isCancelled,
              !store.restore.flags.isUnmuteAborted else {
            return RestoreFootswitchResult(label: label, preset: presetNumber, ok: false, error: "Restore stopped before assigning footswitch \(label).")
        }
        do {
            let st = try await session.assignFootswitch(slot: slot, presetIndex: presetNumber - 1)
            guard store.connected, store.session === session else {
                return RestoreFootswitchResult(label: label, preset: presetNumber, ok: false, error: "Pedal disconnected while assigning footswitch \(label).")
            }
            _ = await store.applyState(st, presetLoad: false, reload: false)
            let ok = st.footswitch[slot] == (presetNumber - 1)
            return RestoreFootswitchResult(
                label: label,
                preset: presetNumber,
                ok: ok,
                error: ok ? nil : "Pedal did not confirm footswitch \(label) -> Preset \(presetNumber)."
            )
        } catch {
            return RestoreFootswitchResult(label: label, preset: presetNumber, ok: false, error: "Could not assign footswitch \(label): \(error)")
        }
    }

    func writeRestoreJournal(backupId: String, runToken: String, journal: RestoreJournal, create: Bool) async -> RestoreJournalIOError {
        let lib = await MainActor.run { store?.libraryStore }
        guard let lib else { return RestoreJournalIOError(ok: false, error: "Library storage is unavailable.") }
        do {
            _ = try lib.writeRestoreJournal(backupId: backupId, runToken: runToken, journal: journal, create: create)
            return RestoreJournalIOError(ok: true)
        } catch let err as LibraryStoreError {
            let isConflict: Bool = {
                if case .restoreJournalConflict = err { return true }
                return false
            }()
            return RestoreJournalIOError(ok: false, conflict: isConflict, error: err.localizedDescription)
        } catch {
            return RestoreJournalIOError(ok: false, error: error.localizedDescription)
        }
    }

    func clearRestoreJournal(backupId: String, runToken: String) async -> RestoreJournalIOError {
        let lib = await MainActor.run { store?.libraryStore }
        guard let lib else { return RestoreJournalIOError(ok: false, error: "Library storage is unavailable.") }
        do {
            _ = try lib.clearRestoreJournal(backupId: backupId, runToken: runToken)
            return RestoreJournalIOError(ok: true)
        } catch {
            return RestoreJournalIOError(ok: false, error: error.localizedDescription)
        }
    }
}
