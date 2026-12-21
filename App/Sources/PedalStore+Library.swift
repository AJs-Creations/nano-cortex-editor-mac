// Phase C: Send to Pedal from Local Library (unsaved live edits ONLY).
//
// Hard safety invariants (parity with Electron PR #64 + MCP import_preset):
//   1. Pin preset identity, connection, session, and load token SYNCHRONOUSLY BEFORE any async
//      library row lookup (and claim `librarySendPreparing` synchronously so concurrent sends race-abort).
//   2. Re-verify the pinned target after every `await` (row lookup, format check, cab read, library read,
//      AND after the user clicks Apply in the confirmation dialog). Any preset switch or reconnect
//      aborts cleanly with ZERO packets sent.
//   3. Route through the same Import Summary Confirmation dialog semantics as MCP `import_preset`:
//      loudness jump notices, missing capture/cab choices (`Keep current` / `Turn off`), optional
//      `Open in Cortex Cloud` for valid UUIDs, expression OFF by default, and ZERO persistent shared
//      cab-slot mic mutation option (matches MCP no-persistent-mic policy!).
//   4. Applies unsaved live edits ONLY — NEVER sends type-3 Save packets or type-94 shared cab-mic writes!

import Foundation
import NanoCore

struct LibrarySendError: Error, Equatable, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct LibrarySendConfirmation: Identifiable {
    let id = UUID()
    let libraryId: String
    let presetName: String
    let presetNumber: Int
    let presetData: Data
    let target: PresetImportTarget
    let pinnedLoad: Int
    let plan: PresetImportPlan
    let loudnessNotices: [String]
    let captureCloudUUID: String?
    let warnings: [String]
    let dirtyWarning: Bool
    var missingCapture: PresetImportOptions.MissingReferencePolicy = .keep
    var missingCab: PresetImportOptions.MissingReferencePolicy = .keep
    var applyExpression: Bool = false

    /// Strictly false: Library Send matches MCP `import_preset` no-persistent-mic policy.
    let allowPersistentCabMic: Bool = false

    var captureIsMissing: Bool {
        if case .missing = plan.capture { return true }
        return false
    }

    var missingCaptureName: String? {
        if case .missing(let name, _, _, _) = plan.capture { return name }
        return nil
    }

    var cabIsMissing: Bool {
        if case .missing = plan.cab { return true }
        return false
    }

    var missingCabName: String? {
        if case .missing(let name, _, _) = plan.cab { return name }
        return nil
    }

    var sharedCabMicDiffNote: String? {
        guard case .selectSlot(let slot, _, _, _, true) = plan.cab, plan.cabMicDiffers else { return nil }
        return "Shared cab slot \(slot) microphone differs from this preset and will NOT be changed by Send to Pedal (matching MCP import_preset policy)."
    }
}

extension PedalStore {
    /// Live-synced readiness flag for ALL Library Send buttons (inspector + grid cards + backups).
    /// Directly reads `@Observable` properties so SwiftUI re-renders immediately on connect/disconnect/settled changes.
    var canSendLibraryPreset: Bool {
        connected && state != nil && presetFileRefusal == nil && !librarySendPreparing
    }

    var sendLibraryPresetDisabledReason: String {
        if !connected || state == nil { return "Connect your Nano Cortex to send presets." }
        if librarySendPreparing { return "Preparing preset send…" }
        return presetFileRefusal ?? "Connect your Nano Cortex to send presets."
    }

    /// Prepares a Library preset for Send to Pedal, pinning preset/connection SYNCHRONOUSLY BEFORE any async lookup!
    /// Opens `librarySendConfirmation` (the Import Summary Confirmation sheet) on success.
    /// Never writes a single packet during preparation.
    @discardableResult
    func prepareLibrarySend(
        id: String,
        fetchPreset: (@Sendable () async throws -> LibraryPresetRecord)? = nil
    ) async -> Result<LibrarySendConfirmation, LibrarySendError> {
        // STEP 1 (SYNCHRONOUS): Check readiness, pin sound/connection/session/load, and claim lock BEFORE first await!
        if let refusal = presetFileRefusal {
            toast(refusal)
            return .failure(LibrarySendError(message: refusal))
        }
        guard !librarySendPreparing else {
            let msg = "A preset send from the library is already starting. Try again in a moment."
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }
        guard connected, state != nil, let initialSession = session else {
            let msg = "Connect your Nano Cortex to send presets."
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        let initialSound = currentSound
        let initialConn = firstRead.number
        let initialLoad = loads.load
        librarySendPreparing = true
        defer { librarySendPreparing = false }

        // Read generation for the synchronously pinned session and confirm nothing moved.
        let initialGen = await initialSession.currentPresetGeneration
        guard session === initialSession,
              connected,
              firstRead.number == initialConn,
              stillOn(initialSound),
              loads.load == initialLoad,
              !loads.loading else {
            let msg = abortReason(session: initialSession, conn: initialConn, stage: "before reading the library preset")
            append("Library Send aborted: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        let target = PresetImportTarget(
            sound: initialSound,
            connection: initialConn,
            session: initialSession,
            generation: initialGen
        )

        func stillPinned() async -> Bool {
            guard session === target.session,
                  connected,
                  firstRead.number == target.connection,
                  stillOn(target.sound),
                  loads.load == initialLoad,
                  !loads.loading else { return false }
            return await target.session.currentPresetGeneration == target.generation
        }

        // STEP 2 (ASYNC ROW LOOKUP): Now fetch the preset from the library using the pinned target.
        let libStore = self.libraryStore
        let record: LibraryPresetRecord
        do {
            if let fetchPreset {
                record = try await fetchPreset()
            } else {
                record = try await Task.detached(priority: .userInitiated) {
                    try libStore.getPreset(id: id)
                }.value
            }
        } catch {
            let msg = error.localizedDescription
            append("Library Send failed: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        guard await stillPinned() else {
            let msg = abortReason(session: target.session, conn: target.connection, stage: "while reading the library preset")
            append("Library Send aborted: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        // STEP 3: Validate format off main actor.
        let precheck = await Task.detached(priority: .userInitiated) {
            NanoPresetChecker.shared.check(record.rawData)
        }.value
        guard await stillPinned() else {
            let msg = abortReason(session: target.session, conn: target.connection, stage: "while validating the preset")
            append("Library Send aborted: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }
        guard precheck.ok, precheck.kind == .preset else {
            let msg = precheck.errors.first?.message ?? "This preset failed validation and cannot be sent."
            append("Library Send rejected: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        // STEP 4: Ensure cab tone (for loudness check) and pedal library are available.
        if cab.on && !cab.fromLibrary && cab.slot > 0 && !cab.loaded {
            askForCab()
            let end = Date().addingTimeInterval(1.5)
            while !cab.loaded && Date() < end && session === target.session && stillOn(target.sound) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        guard await stillPinned() else {
            let msg = abortReason(session: target.session, conn: target.connection, stage: "while reading cab settings")
            append("Library Send aborted: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        let pedalLib = await ensureLibrary()
        guard await stillPinned() else {
            let msg = abortReason(session: target.session, conn: target.connection, stage: "while reading the pedal library")
            append("Library Send aborted: \(msg)")
            toast(msg)
            return .failure(LibrarySendError(message: msg))
        }

        let env = PresetImportEnvironment(
            captureSlotNames: metadata?.captureNames ?? [],
            cabSlotNames: metadata?.irNames ?? [],
            library: pedalLib,
            currentCabMic: cab.mic,
            currentCabPosition: cab.position,
            firmware: state?.firmware,
            tempoIsGlobal: tempoIsGlobal,
            externalMidiClock: tempoLocked
        )
        let plan: PresetImportPlan
        switch PresetImportPlanner.plan(checked: precheck, environment: env, options: .init()) {
        case .invalid(let summary, _):
            append("Library Send rejected: \(summary)")
            toast(summary)
            return .failure(LibrarySendError(message: summary))
        case .valid(let p):
            plan = p
        }

        let loudness = LibraryCore.computeLoudnessNotices(
            plan: plan,
            currentAmpLevelRaw: amp[.level] ?? 0,
            currentCaptureVolumeDb: captureVolumeDb,
            currentCabLevelDb: cab.levelDb,
            cabLevelKnown: cab.known.contains(.level)
        )
        let cloudUUID = LibraryCore.normalizedCloudUUID(record.preset["preset"]?["capture"]?["cloudId"]?.stringValue)
        let warnings = Array(NSOrderedSet(array: plan.warnings + plan.unapplied + record.warnings.map { ($0.path.isEmpty ? "" : "\($0.path): ") + $0.message })) as? [String] ?? plan.warnings

        let confirmation = LibrarySendConfirmation(
            libraryId: record.id,
            presetName: plan.presetName,
            presetNumber: target.sound.preset + 1,
            presetData: record.rawData,
            target: target,
            pinnedLoad: initialLoad,
            plan: plan,
            loudnessNotices: loudness,
            captureCloudUUID: cloudUUID,
            warnings: warnings,
            dirtyWarning: dirtyForPrompt
        )
        librarySendConfirmation = confirmation
        return .success(confirmation)
    }

    /// Confirms and applies a prepared Library Send as UNSAVED LIVE EDITS ONLY.
    /// Zero type-3 Save frames; zero persistent shared cab-slot mic writes.
    /// Aborts with zero writes if preset or connection changed while the confirmation dialog was open.
    @discardableResult
    func confirmLibrarySend(
        _ confirmation: LibrarySendConfirmation,
        showReportSheet: Bool = true
    ) async -> PresetImportReport {
        librarySendConfirmation = nil
        let target = confirmation.target
        let sameGen = await target.session.currentPresetGeneration == target.generation
        guard session === target.session,
              connected,
              firstRead.number == target.connection,
              stillOn(target.sound),
              loads.load == confirmation.pinnedLoad,
              !loads.loading,
              sameGen else {
            let reason = abortReason(
                session: target.session,
                conn: target.connection,
                stage: "while the confirmation dialog was open"
            )
            append("Library Send aborted: \(reason)")
            toast(reason)
            let rep = PresetImportReport(
                status: .aborted,
                presetName: confirmation.presetName,
                fileName: confirmation.presetName,
                summary: reason,
                errors: [],
                warnings: confirmation.warnings,
                unapplied: [],
                mismatches: []
            )
            lastImportReport = rep
            if showReportSheet { presetImportReport = rep }
            return rep
        }

        let options = PresetImportOptions(
            missingCapture: confirmation.missingCapture,
            missingCab: confirmation.missingCab,
            applyExpression: confirmation.applyExpression
        )
        return await importPreset(
            data: confirmation.presetData,
            fileName: confirmation.presetName,
            target: target,
            options: options,
            showReportSheet: showReportSheet
        )
    }

    private func abortReason(session targetSession: Session, conn targetConn: Int?, stage: String) -> String {
        let disconnected = !connected || session !== targetSession || firstRead.number != targetConn
        return disconnected
            ? "The connection to the pedal changed \(stage), so nothing was sent."
            : "The pedal switched presets \(stage), so nothing was sent."
    }
}
