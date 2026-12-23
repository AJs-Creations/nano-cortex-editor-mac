// Single-preset JSON export and live-edit import (nano-preset 1.0-draft.1).
//
// Export builds a NanoCore `PresetExportSnapshot` (referencing captures only,
// keeping factory cab mic+position, never querying bypassed effects, never
// including serial/pedal name, reporting fractional gate raw rounding or unknown
// cab tone rather than inventing raw values) and writes canonical JSON.
//
// Import validates strictly via `NanoPresetChecker` before touching the pedal,
// locks onto the target preset + Session presetGeneration BEFORE the first await
// (including audition stop) through final read-back, applies every preset-scoped
// part of the sound — including switched-off effects and bypassed cab tone —
// NEVER silently mutates shared persistent cab-slot mic/position (DECISIONS #11),
// NEVER queries bypassed effect values (crash risk on real hardware), NEVER
// auto-saves, requires fresh read-back replies (never comparing optimistic local
// writes against themselves), and keeps the preset marked unsaved for the user
// to choose Save / Save as / Discard.

import Foundation
import NanoCore

/// Structured result of an attempted preset JSON import.
struct PresetImportReport: Identifiable, Equatable {
    enum Status: Equatable {
        case applied
        case appliedWithWarnings
        case aborted
        case failed
    }

    let id = UUID()
    let status: Status
    let presetName: String
    let fileName: String?
    let summary: String
    let errors: [PresetFormatFinding]
    let warnings: [String]
    let unapplied: [String]
    let mismatches: [PresetImportMismatch]
    let readBackOk: Bool
    let appliedSteps: Int
    let failedSteps: [String]
    let unverifiedReadbacks: [String]
    let skippedSlots: [Slot]
    let missingCapture: String?
    let missingCab: String?

    init(
        status: Status,
        presetName: String,
        fileName: String?,
        summary: String,
        errors: [PresetFormatFinding],
        warnings: [String],
        unapplied: [String],
        mismatches: [PresetImportMismatch],
        readBackOk: Bool = false,
        appliedSteps: Int = 0,
        failedSteps: [String] = [],
        unverifiedReadbacks: [String] = [],
        skippedSlots: [Slot] = [],
        missingCapture: String? = nil,
        missingCab: String? = nil
    ) {
        self.status = status
        self.presetName = presetName
        self.fileName = fileName
        self.summary = summary
        self.errors = errors
        self.warnings = warnings
        self.unapplied = unapplied
        self.mismatches = mismatches
        self.readBackOk = readBackOk
        self.appliedSteps = appliedSteps
        self.failedSteps = failedSteps
        self.unverifiedReadbacks = unverifiedReadbacks
        self.skippedSlots = skippedSlots
        self.missingCapture = missingCapture
        self.missingCab = missingCab
    }

    var hasDetails: Bool { !errors.isEmpty || !warnings.isEmpty || !unapplied.isEmpty || !mismatches.isEmpty }
}

struct PresetExportPayload: Equatable {
    let data: Data
    let suggestedName: String
    let presetName: String
    let presetNumber: Int
    let warnings: [String]
    let unreadSlots: [Slot]
}

/// Pinned target identity captured BEFORE opening the file picker or starting file I/O,
/// so a preset switch or reconnect during file load never retargets the import onto another preset.
struct PresetImportTarget {
    let sound: PedalStore.Sound
    let connection: Int?
    let session: Session
    let generation: UInt64
}

extension PedalStore {
    /// Why preset export/import may not start right now; nil when ready.
    var presetFileRefusal: String? {
        if let why = firstReadRefusal { return why }
        guard state != nil else { return "Connect your Nano Cortex and wait for a preset to load." }
        if loads.loading { return "The preset is still loading. Try again in a moment." }
        if !reorder.knowledge.allowsCurrentPresetActions {
            return reorder.knowledge.changing ? Self.positionsChanging : PresetKnowledge.message
        }
        if saving { return Self.saveRunning }
        if backup.running { return "A pedal backup is in progress. Wait for it to finish." }
        if restore.running { return "A pedal restore is in progress. Wait for it to finish." }
        if importingPreset || librarySendPreparing { return "A preset import is already running. Wait for it to finish." }
        if uploading || scanning != nil || reorder.moving {
            return "Another pedal operation is in progress. Try again when it finishes."
        }
        return nil
    }

    /// Suggested sanitized `.nano-preset.json` file name for the currently loaded preset.
    func suggestedExportFileName() -> String {
        PresetFileName.suggested(for: currentExportPresetName())
    }

    /// Preset name for export: uses the pedal's stored name (preserving a preset literally named "Empty"
    /// when it is not in `emptyPresets`), falling back to "Preset N" for a truly empty slot.
    func currentExportPresetName() -> String {
        let i = presetIndex
        if let stored = storedName(i), !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return stored
        }
        return "Preset \(i + 1)"
    }

    // MARK: - Export

    /// Builds canonical `nano-preset` JSON data for the currently loaded preset.
    /// Never queries bypassed effect values (crash risk on real hardware) and never writes to the pedal.
    func buildCurrentPresetExportData(
        exportedAt: Date = Date(),
        includeRaw: Bool = true,
        includeExpression: Bool = true,
        metaAuthor: String? = nil,
        metaDescription: String? = nil,
        pinnedSound: PedalStore.Sound? = nil,
        pinnedConnection: Int?? = nil
    ) async -> Result<PresetExportPayload, PresetExportError> {
        if let refusal = presetFileRefusal {
            return .failure(PresetExportError(message: refusal))
        }
        let sound = pinnedSound ?? currentSound
        let conn = pinnedConnection ?? firstRead.number
        guard let activeSession = session, state != nil else {
            return .failure(PresetExportError(message: "Connect your Nano Cortex to export a preset."))
        }
        guard firstRead.number == conn, stillOn(sound) else {
            return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export started."))
        }

        // Wait briefly for cab tone if cab is on from a slot and still loading.
        if cab.on && !cab.fromLibrary && cab.slot > 0 && !cab.loaded {
            askForCab()
            let end = Date().addingTimeInterval(1.5)
            while !cab.loaded && Date() < end && session === activeSession && stillOn(sound) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        let lib = await ensureLibrary()
        guard session === activeSession, firstRead.number == conn, stillOn(sound), let latestState = state else {
            return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export completed."))
        }

        // Overlay live store edits onto the cached StateDump so unsynced live edits (amp, gate, capture)
        // are exported accurately without requiring an intermediate state refresh.
        var exportState = state ?? latestState
        if let v = amp[.gain] { exportState.gain = v }
        if let v = amp[.bass] { exportState.bass = v }
        if let v = amp[.mid] { exportState.mid = v }
        if let v = amp[.treble] { exportState.treble = v }
        if let v = amp[.level] { exportState.level = v }
        exportState.gateOn = gateOn
        if gate != exportState.gate { exportState.gate = gate }
        if abs(captureVolumeDb - Capture.rawToDb(exportState.captureVolumeRaw)) > 1e-6 {
            exportState.captureVolumeRaw = Capture.dbToRaw(captureVolumeDb)
        }
        if !captureOn {
            exportState.capturePosition = 0
        } else if let slot = captureSlot, (1...25).contains(slot) {
            let prevSlot = exportState.captureSlot
            exportState.captureBank = ((slot - 1) / 5) + 1
            exportState.capturePosition = ((slot - 1) % 5) + 1
            if !captureName.isEmpty { exportState.captureName = captureName }
            if prevSlot != slot { exportState.captureId = "" }
        } else if captureFromLibrary {
            exportState.capturePosition = 6
            if !captureName.isEmpty { exportState.captureName = captureName }
        }

        // Optionally fetch capture details for the active slot so Cortex Cloud IDs / authors are preserved
        // as references only (never binary capture data).
        var capCloudId: String? = nil
        var capAuthor: String? = nil
        if exportState.captureOn, let capSlot = exportState.captureSlot {
            if let details = await fetchCaptureInfo(slot: capSlot), details.ok {
                capCloudId = details.cloudId
                if !details.author.isEmpty { capAuthor = details.author }
            }
            guard session === activeSession, firstRead.number == conn, stillOn(sound) else {
                return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export completed."))
            }
        }

        let name = currentExportPresetName()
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
        let exp: ExpressionAssignments?
        if includeExpression {
            let freshExp = try? await activeSession.readExpression(index: exportState.presetIndex)
            // Always revalidate pinned preset & connection after await — even when readExpression failed/threw!
            guard session === activeSession, firstRead.number == conn, stillOn(sound) else {
                return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export completed."))
            }
            if let freshExp {
                expression = freshExp
                expressionPreset = exportState.presetIndex
                exp = freshExp
            } else {
                exp = (expressionPreset == exportState.presetIndex) ? expression : nil
            }
        } else {
            exp = nil
        }
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.1"

        let snapshot = PresetExportSnapshot(
            presetName: name,
            state: exportState,
            blocks: blocks,
            cab: cabSnap,
            tempo: presetTempo ?? exportState.tempo,
            expression: exp,
            library: lib,
            captureCloudId: capCloudId,
            captureAuthor: capAuthor,
            appVersion: appVersion,
            exportedAt: exportedAt,
            includeRaw: includeRaw,
            metaAuthor: metaAuthor,
            metaDescription: metaDescription
        )
        switch PresetExporter.export(snapshot) {
        case .failure(let reason):
            return .failure(PresetExportError(message: reason.message))
        case .success(let output):
            return .success(PresetExportPayload(
                data: output.data,
                suggestedName: PresetFileName.suggested(for: name),
                presetName: name,
                presetNumber: exportState.presetIndex + 1,
                warnings: output.warnings,
                unreadSlots: output.unreadSlots
            ))
        }
    }

    /// Writes the current preset export JSON to `url` atomically.
    @discardableResult
    func exportCurrentPreset(to url: URL) async -> String? {
        switch await buildCurrentPresetExportData() {
        case .failure(let err):
            append("Export failed: \(err.message)")
            toast(err.message)
            return err.message
        case .success(let payload):
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.data.write(to: url, options: .atomic)
                for w in payload.warnings { append("Export note: \(w)") }
                let note = payload.warnings.isEmpty ? "" : " (\(payload.warnings.count) note\(payload.warnings.count == 1 ? "" : "s") in Activity log)"
                append("Exported preset \(presetIndex + 1) to \(url.lastPathComponent)")
                toast("Exported \(url.lastPathComponent)\(note)")
                return nil
            } catch {
                let msg = "Could not write \(url.lastPathComponent): \(error.localizedDescription)"
                append("Export failed: \(msg)")
                toast(msg)
                return msg
            }
        }
    }

    // MARK: - Import (unsaved live edits only — NEVER auto-saves, NEVER mutates shared cab slots!)

    /// Captures the current preset identity & session generation before file selection / file I/O.
    func captureImportTarget() async -> PresetImportTarget? {
        guard presetFileRefusal == nil, let activeSession = session else { return nil }
        let sound = currentSound
        let conn = firstRead.number
        let gen = await activeSession.currentPresetGeneration
        guard session === activeSession, connected, firstRead.number == conn, stillOn(sound) else { return nil }
        return PresetImportTarget(sound: sound, connection: conn, session: activeSession, generation: gen)
    }

    /// Reads a preset file off the main thread while enforcing the pinned target lock captured BEFORE file I/O.
    /// Claims `importingPreset` ownership synchronously before the first await so concurrent imports cannot race.
    /// If the pedal switches presets or disconnects/reconnects while the file is loading, aborts cleanly with 0 bytes sent.
    @discardableResult
    func importPreset(
        from url: URL,
        target pinnedTarget: PresetImportTarget? = nil,
        readFile: (@Sendable (URL) async throws -> Data)? = nil,
        showReportSheet: Bool = true
    ) async -> PresetImportReport {
        let fileName = url.lastPathComponent
        func reportFailure(_ msg: String, errors: [PresetFormatFinding] = [], status: PresetImportReport.Status = .failed, recordReport: Bool = true) -> PresetImportReport {
            append("Import \(status == .aborted ? "aborted" : "failed"): \(msg)")
            toast(msg)
            let rep = PresetImportReport(
                status: status, presetName: fileName, fileName: fileName,
                summary: msg, errors: errors, warnings: [], unapplied: [], mismatches: []
            )
            if recordReport {
                lastImportReport = rep
                if showReportSheet { presetImportReport = rep }
            }
            return rep
        }

        // Refuse immediately BEFORE claiming ownership if another import is already running or pedal isn't ready.
        if let refusal = presetFileRefusal {
            return reportFailure(refusal, recordReport: !importingPreset)
        }
        guard let initialSession = pinnedTarget?.session ?? session else {
            return reportFailure("Connect your Nano Cortex to import a preset.")
        }
        let initialSound = pinnedTarget?.sound ?? currentSound
        let initialConn = pinnedTarget?.connection ?? firstRead.number

        // Claim exclusive import ownership synchronously BEFORE the first await.
        importingPreset = true
        defer {
            importingPreset = false
            importFXCapture = nil
            importCabCapture = nil
        }

        let target: PresetImportTarget
        if let pinnedTarget {
            target = pinnedTarget
        } else {
            let gen = await initialSession.currentPresetGeneration
            guard session === initialSession, connected, firstRead.number == initialConn, stillOn(initialSound) else {
                let disconnected = !connected || session !== initialSession || firstRead.number != initialConn
                let reason = disconnected
                    ? "The connection to the pedal changed before reading \(fileName). Import was cancelled."
                    : "The pedal switched presets before reading \(fileName). Import was cancelled so edits do not land on the wrong preset."
                return reportFailure(reason, status: .aborted)
            }
            target = PresetImportTarget(sound: initialSound, connection: initialConn, session: initialSession, generation: gen)
        }

        // Verify pinned target BEFORE disk I/O too (e.g. if preset switched while the Open panel was up).
        let genBeforeRead = await target.session.currentPresetGeneration
        guard session === target.session, connected, firstRead.number == target.connection, stillOn(target.sound), genBeforeRead == target.generation else {
            let disconnected = !connected || session !== target.session || firstRead.number != target.connection
            let reason = disconnected
                ? "The connection to the pedal changed before reading \(fileName). Import was cancelled."
                : "The pedal switched presets before reading \(fileName). Import was cancelled so edits do not land on the wrong preset."
            return reportFailure(reason, status: .aborted)
        }

        let data: Data
        do {
            if let readFile {
                data = try await readFile(url)
            } else {
                data = try await PresetFileReader.readBounded(url: url)
            }
        } catch let err as PresetFileReadError {
            let findings: [PresetFormatFinding] = {
                if case .tooLarge = err { return [PresetFormatFinding(code: "file.tooLarge", path: "", message: err.message)] }
                return []
            }()
            return reportFailure(err.message, errors: findings)
        } catch {
            return reportFailure("Could not read \(fileName): \(error.localizedDescription)")
        }

        // Verify pinned preset & connection token IMMEDIATELY after file I/O before touching the pedal.
        let sameGen = await target.session.currentPresetGeneration == target.generation
        let stillSame = session === target.session && connected && firstRead.number == target.connection && stillOn(target.sound) && sameGen
        guard stillSame else {
            let disconnected = !connected || session !== target.session || firstRead.number != target.connection
            let reason = disconnected
                ? "The connection to the pedal changed while reading \(fileName). Import was cancelled."
                : "The pedal switched presets while reading \(fileName). Import was cancelled so edits do not land on the wrong preset."
            return reportFailure(reason, status: .aborted)
        }

        return await runOwnedImport(data: data, fileName: fileName, target: target, options: .init(), showReportSheet: showReportSheet)
    }

    /// Imports a `nano-preset` JSON file as unsaved live edits onto the currently loaded preset.
    /// Never calls Save, Save as, or Rename, and never sends persistent shared cab-slot mic/position writes.
    /// Claims `importingPreset` ownership synchronously before the first await so concurrent imports cannot race.
    /// Aborts immediately if the preset changes or link drops at ANY point (including file load, audition stop, and final read-back).
    @discardableResult
    func importPreset(
        data: Data,
        fileName: String? = nil,
        target pinnedTarget: PresetImportTarget? = nil,
        options: PresetImportOptions = .init(),
        showReportSheet: Bool = true
    ) async -> PresetImportReport {
        func finishRefusal(_ summary: String, status: PresetImportReport.Status = .failed, recordReport: Bool = true) -> PresetImportReport {
            let report = PresetImportReport(
                status: status,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: summary,
                errors: [],
                warnings: [],
                unapplied: [],
                mismatches: []
            )
            if recordReport {
                lastImportReport = report
                if showReportSheet { presetImportReport = report }
            }
            return report
        }

        if let refusal = presetFileRefusal {
            append("Import refused: \(refusal)")
            toast(refusal)
            return finishRefusal(refusal, recordReport: !importingPreset)
        }

        let initialSound = pinnedTarget?.sound ?? currentSound
        let initialConn = pinnedTarget?.connection ?? firstRead.number
        guard let activeSession = pinnedTarget?.session ?? session else {
            let msg = "Connect your Nano Cortex to import a preset."
            toast(msg)
            return finishRefusal(msg)
        }

        // Claim exclusive import ownership synchronously BEFORE the first await (generation read / detached parse).
        importingPreset = true
        defer {
            importingPreset = false
            importFXCapture = nil
            importCabCapture = nil
        }

        let target: PresetImportTarget
        if let pinnedTarget {
            target = pinnedTarget
        } else {
            let gen = await activeSession.currentPresetGeneration
            guard session === activeSession, connected, firstRead.number == initialConn, stillOn(initialSound) else {
                let disconnected = !connected || session !== activeSession || firstRead.number != initialConn
                let reason = disconnected
                    ? "The connection to the pedal was lost before importing. Remaining changes were cancelled."
                    : "The pedal switched presets before importing. Remaining changes were cancelled so edits do not land on the wrong preset."
                append("Import aborted: \(reason)")
                toast(reason)
                return finishRefusal(reason, status: .aborted)
            }
            target = PresetImportTarget(sound: initialSound, connection: initialConn, session: activeSession, generation: gen)
        }

        return await runOwnedImport(data: data, fileName: fileName, target: target, options: options, showReportSheet: showReportSheet)
    }

    /// Executes the import while the caller holds exclusive `importingPreset` ownership (with `defer` cleanup).
    private func runOwnedImport(
        data: Data,
        fileName: String?,
        target: PresetImportTarget,
        options: PresetImportOptions,
        showReportSheet: Bool
    ) async -> PresetImportReport {
        func finish(_ report: PresetImportReport) -> PresetImportReport {
            lastImportReport = report
            if showReportSheet && (report.status != .applied || report.hasDetails) {
                presetImportReport = report
            }
            return report
        }

        let sound = target.sound
        let conn = target.connection
        let activeSession = target.session
        let generation = target.generation

        func stillLocked() async -> Bool {
            guard session === activeSession, connected, firstRead.number == conn, stillOn(sound) else { return false }
            return await activeSession.currentPresetGeneration == generation
        }

        func makeAbort(_ stage: String, plan: PresetImportPlan?) -> PresetImportReport {
            let disconnected = !connected || session !== activeSession || firstRead.number != conn
            let reason = disconnected
                ? "The connection to the pedal was lost while importing (\(stage)). Remaining changes were cancelled."
                : "The pedal switched presets while importing (\(stage)). Remaining changes were cancelled so edits do not land on the wrong preset."
            append("Import aborted: \(reason)")
            toast(reason)
            return finish(PresetImportReport(
                status: .aborted,
                presetName: plan?.presetName ?? (fileName ?? "Preset"),
                fileName: fileName,
                summary: reason,
                errors: [],
                warnings: plan?.warnings ?? [],
                unapplied: plan?.unapplied ?? [],
                mismatches: []
            ))
        }

        // Step 1: Strict file/schema/meaning validation OFF the main actor BEFORE sending a single byte to the pedal
        // (not even a library query or audition stop). The parsed `precheck` result is reused directly by the planner
        // below so valid JSON is never parsed a second time on the main actor.
        guard await stillLocked() else { return makeAbort("starting import", plan: nil) }
        let precheck = await Task.detached(priority: .userInitiated) {
            NanoPresetChecker.shared.check(data)
        }.value
        if !precheck.ok {
            let first = precheck.errors.first?.message ?? "The file is not a valid preset."
            let extra = precheck.errors.count > 1 ? " (\(precheck.errors.count) problems in total.)" : ""
            let summary = first + extra
            append("Import rejected (\(fileName ?? "file")): \(summary)")
            toast("Could not import preset: \(summary)")
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: summary,
                errors: precheck.errors,
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        }
        if precheck.kind != .preset {
            let summary = precheck.kind == .backup
                ? "This file is a whole-pedal backup (nano-backup), not a single preset (nano-preset)."
                : "This file is not a nano-preset file."
            append("Import rejected (\(fileName ?? "file")): \(summary)")
            toast("Could not import preset: \(summary)")
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: summary,
                errors: [PresetFormatFinding(code: "format.unknown", path: "format", message: summary)],
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        }

        guard await stillLocked() else { return makeAbort("validating file", plan: nil) }

        // Stop any running audition first, then verify the preset-change lock immediately.
        if let auditionStop = await auditionRefusal("Preset import") {
            guard await stillLocked() else { return makeAbort("stopping preview", plan: nil) }
            append("Import refused: \(auditionStop)")
            toast(auditionStop)
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: auditionStop,
                errors: [],
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        }
        guard await stillLocked() else { return makeAbort("stopping preview", plan: nil) }

        // Fetch library before planning so capture hashes/names and factory cabs resolve accurately.
        let lib = await ensureLibrary()
        guard await stillLocked() else { return makeAbort("reading library", plan: nil) }

        let env = PresetImportEnvironment(
            captureSlotNames: metadata?.captureNames ?? [],
            cabSlotNames: metadata?.irNames ?? [],
            library: lib,
            currentCabMic: cab.mic,
            currentCabPosition: cab.position,
            firmware: state?.firmware,
            tempoIsGlobal: tempoIsGlobal,
            externalMidiClock: tempoLocked
        )

        let plan: PresetImportPlan
        switch PresetImportPlanner.plan(checked: precheck, environment: env, options: options) {
        case .invalid(let summary, let errors):
            append("Import rejected (\(fileName ?? "file")): \(summary)")
            toast("Could not import preset: \(summary)")
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: summary,
                errors: errors,
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        case .valid(let p):
            plan = p
        }

        // Cancel any delayed post-enable FX reads so nothing fires behind our back.
        enableReads.values.forEach { $0.cancel() }
        enableReads = [:]

        var warnings = plan.warnings
        var unapplied = plan.unapplied
        var writeFailures: [String] = []
        var appliedSteps = 0
        let settle = Duration.milliseconds(importSettleMs)

        func sendStep(_ label: String, _ op: () async -> Bool) async -> Bool {
            let ok = await op()
            if ok { appliedSteps += 1 }
            else { writeFailures.append(label) }
            return ok
        }

        append("Importing “\(plan.presetName)” as unsaved live edits onto preset \(sound.preset + 1)…")

        // Step 2: Amp knobs (all 5)
        for knob in AmpKnob.allCases {
            guard await stillLocked() else { return makeAbort("amp \(knob.rawValue)", plan: plan) }
            if let raw = plan.ampRaw[knob] {
                amp[knob] = raw
                _ = await sendStep("Amp \(knob.rawValue)") { await activeSession.setAmp(knob, raw, expectedGeneration: generation) }
            }
        }

        // Step 3: Capture volume + slot/bypass
        guard await stillLocked() else { return makeAbort("capture volume", plan: plan) }
        captureVolumeDb = Capture.rawToDb(plan.captureVolumeRaw)
        _ = await sendStep("Capture volume") { await activeSession.setCaptureVolume(raw: plan.captureVolumeRaw, expectedGeneration: generation) }

        guard await stillLocked() else { return makeAbort("capture", plan: plan) }
        switch plan.capture {
        case .bypass:
            captureOn = false
            _ = await sendStep("Capture bypass") { await activeSession.bypassCapture(expectedGeneration: generation) }
        case .selectSlot(let slot, let name):
            captureOn = true; captureSlot = slot; captureFromLibrary = false; captureName = name
            _ = await sendStep("Capture slot \(slot)") { await activeSession.selectCapture(slot: slot, expectedGeneration: generation) }
        case .missing:
            if plan.missingCapturePolicy == .bypass {
                captureOn = false
                _ = await sendStep("Capture off (missing)") { await activeSession.bypassCapture(expectedGeneration: generation) }
            }
        }

        // Step 4: Gate on/off + reduction raw (supports values outside 108–208 too)
        guard await stillLocked() else { return makeAbort("gate", plan: plan) }
        gateOn = plan.gateOn
        _ = await sendStep("Gate on/off") { await activeSession.setGate(on: plan.gateOn, expectedGeneration: generation) }
        guard await stillLocked() else { return makeAbort("gate reduction", plan: plan) }
        gate = GateReduction(raw: plan.gateReductionRaw)
        _ = await sendStep("Gate reduction") { await activeSession.setGateReduction(raw: plan.gateReductionRaw, expectedGeneration: generation) }

        // Step 5: Cab slot/bypass + preset-scoped tone (level/HPF/LPF).
        // NEVER send persistent shared cab-slot mic/position writes (type 94 field 3) silently during
        // live-edit import (DECISIONS #11): read-back verification reports any mic/position difference clearly.
        guard await stillLocked() else { return makeAbort("cab", plan: plan) }
        switch plan.cab {
        case .bypass:
            let cabSelected = await sendStep("Cab bypass") { await activeSession.selectCab(slot: 0, expectedGeneration: generation) }
            guard await stillLocked() else { return makeAbort("cab tone", plan: plan) }
            if cabSelected {
                cab.on = false; cab.slot = 0; cab.fromLibrary = false; cab.known = []
                // Cab level, high pass, and low pass are preset-scoped and applied when explicitly present
                // in the file (skipped when unread there, e.g. `x-toneUnread: true`, so existing cab tone is preserved).
                if plan.applyCabTone {
                    _ = await sendStep("Cab level") { await activeSession.setCabLevel(normalized: plan.cabLevelNorm, expectedGeneration: generation) }
                    guard await stillLocked() else { return makeAbort("cab high pass", plan: plan) }
                    _ = await sendStep("Cab high pass") { await activeSession.setCabHighPass(normalized: plan.cabHighPassNorm, expectedGeneration: generation) }
                    guard await stillLocked() else { return makeAbort("cab low pass", plan: plan) }
                    _ = await sendStep("Cab low pass") { await activeSession.setCabLowPass(normalized: plan.cabLowPassNorm, expectedGeneration: generation) }
                }
            }
        case .selectSlot(let slot, let name, _, _, _):
            let cabSelected = await sendStep("Cab slot \(slot)") { await activeSession.selectCab(slot: slot, expectedGeneration: generation) }
            guard await stillLocked() else { return makeAbort("cab settings", plan: plan) }
            if cabSelected {
                cab.on = true; cab.slot = slot; cab.fromLibrary = false; cab.name = name; cab.known = []
                try? await Task.sleep(for: settle)
                guard await stillLocked() else { return makeAbort("cab tone", plan: plan) }
                if plan.applyCabTone {   // unread in the file: the pedal keeps its own level and filters
                    _ = await sendStep("Cab level") { await activeSession.setCabLevel(normalized: plan.cabLevelNorm, expectedGeneration: generation) }
                    guard await stillLocked() else { return makeAbort("cab high pass", plan: plan) }
                    _ = await sendStep("Cab high pass") { await activeSession.setCabHighPass(normalized: plan.cabHighPassNorm, expectedGeneration: generation) }
                    guard await stillLocked() else { return makeAbort("cab low pass", plan: plan) }
                    _ = await sendStep("Cab low pass") { await activeSession.setCabLowPass(normalized: plan.cabLowPassNorm, expectedGeneration: generation) }
                }
            }
        case .missing:
            if plan.missingCabPolicy == .bypass {
                let cabOff = await sendStep("Cab off (missing)") { await activeSession.selectCab(slot: 0, expectedGeneration: generation) }
                guard await stillLocked() else { return makeAbort("cab tone", plan: plan) }
                if cabOff {
                    cab.on = false; cab.slot = 0; cab.fromLibrary = false; cab.known = []
                }
            }
        }

        // Step 6: Effects (all 5 slots, INCLUDING switched-off effects; NEVER query bypassed effects!)
        var appliedBypassedBlocks: [Slot: Block] = [:]
        for slot in Slot.allCases {
            guard await stillLocked() else { return makeAbort(slot.title, plan: plan) }
            guard let action = plan.effects[slot] else { continue }
            switch action {
            case .empty:
                var b = blocks[slot] ?? Block(model: nil, on: false)
                b.on = false
                blocks[slot] = b
                _ = await sendStep("\(slot.title) off") { await activeSession.setFX(slot, on: false, expectedGeneration: generation) }
            case .skipNewer:
                break
            case .apply(let model, let on, let unread, let wireFloats, let uiValues):
                var slotWriteOk = true
                var modelWriteOk = true

                // If target is OFF and currently ON, switch OFF first so no 137 read can ever fire for it.
                if !on, blocks[slot]?.on == true {
                    if !(await sendStep("\(slot.title) off") { await activeSession.setFX(slot, on: false, expectedGeneration: generation) }) {
                        slotWriteOk = false
                    }
                    guard await stillLocked() else { return makeAbort(slot.title, plan: plan) }
                }

                // Always select model when differing so we never assume an "Empty" or existing preset has the same model/defaults.
                let modelChanged = blocks[slot]?.model?.id != model.id || blocks[slot]?.unknownId != nil
                if modelChanged {
                    modelWriteOk = await sendStep("\(slot.title) model \(model.name)") { await activeSession.setFXModel(slot, model, expectedGeneration: generation) }
                    if !modelWriteOk { slotWriteOk = false }
                    try? await Task.sleep(for: settle)
                    guard await stillLocked() else { return makeAbort("\(slot.title) parameters", plan: plan) }
                }

                // Write every parameter in wire order (even when `on == false`!), unless selecting the model failed.
                if modelWriteOk {
                    let sortedParams = model.params.sorted { $0.wireIndex < $1.wireIndex }
                    for p in sortedParams {
                        guard await stillLocked() else { return makeAbort("\(slot.title) \(p.name)", plan: plan) }
                        let norm: Float = p.wireIndex < wireFloats.count
                            ? wireFloats[p.wireIndex]
                            : FXParams.normalized(p.defaultValue, meta: p.meta)
                        if !(await sendStep("\(slot.title) \(p.name)") {
                            await activeSession.setFXParam(slot, index: p.wireIndex, normalized: norm, expectedGeneration: generation)
                        }) {
                            slotWriteOk = false
                        }
                    }
                } else if !model.params.isEmpty {
                    let msg = "\(slot.title): skipped parameter writes for “\(model.name)” because selecting the effect model failed."
                    warnings.append(msg)
                    unapplied.append(msg)
                }

                // Apply final on/off state (never enable a slot whose model change failed).
                guard await stillLocked() else { return makeAbort("\(slot.title) on/off", plan: plan) }
                if !modelWriteOk && on {
                    let msg = "\(slot.title): did not switch on because selecting “\(model.name)” failed."
                    warnings.append(msg)
                    unapplied.append(msg)
                } else if !(await sendStep("\(slot.title) \(on ? "on" : "off")") { await activeSession.setFX(slot, on: on, expectedGeneration: generation) }) {
                    slotWriteOk = false
                }

                var b = Block(model: model, on: on, values: uiValues, unknownId: nil, preset: sound.preset)
                b.take(wire: wireFloats)   // as they went out: a new export says the same
                // Only bypassed effects whose writes ALL succeeded keep local written values as display/re-export memory
                // (they cannot be read back); failed writes or active effects stay unloaded so failed values are never exported as known.
                b.loaded = !on && !unread && slotWriteOk
                b.fromSaved = false
                b.preset = sound.preset
                blocks[slot] = b
                if !on && !unread && slotWriteOk { appliedBypassedBlocks[slot] = b }
            }
        }

        // Step 7: Tempo
        if plan.applyTempo {
            guard await stillLocked() else { return makeAbort("tempo", plan: plan) }
            if tempo23 {
                if !hasTempo(plan.tempoBpm) {
                    let hadFailed = live.edits.failed.contains("tempo")
                    setTempo(plan.tempoBpm, live: false)
                    await flushTempo()
                    guard await stillLocked() else { return makeAbort("tempo", plan: plan) }
                    if (live.edits.failed.contains("tempo") && !hadFailed) || live.edits.open("tempo") {
                        writeFailures.append("Tempo")
                    } else {
                        appliedSteps += 1
                    }
                }
            } else {
                presetTempo = plan.tempoBpm
                pedalPlays(plan.tempoBpm)
                _ = await sendStep("Tempo") { await activeSession.setTempo(bpm: plan.tempoBpm, live: false, expectedGeneration: generation) }
            }
        }

        // Step 8: Expression assignments (only when present in JSON and enabled in options)
        if let exp = plan.expression {
            guard await stillLocked() else { return makeAbort("expression assignments", plan: plan) }
            do {
                let ok = try await activeSession.saveExpression(index: sound.preset, exp, expectedGeneration: generation)
                guard await stillLocked() else { return makeAbort("expression assignments", plan: plan) }
                if ok {
                    appliedSteps += 1
                    expression = exp
                    expressionPreset = sound.preset
                } else {
                    writeFailures.append("Expression assignments")
                    let msg = "The pedal refused the expression pedal assignments."
                    warnings.append(msg)
                    unapplied.append(msg)
                }
            } catch TransportError.presetChanged {
                return makeAbort("expression assignments", plan: plan)
            } catch {
                guard await stillLocked() else { return makeAbort("expression assignments", plan: plan) }
                writeFailures.append("Expression assignments")
                let msg = "Expression pedal assignments could not be written."
                warnings.append(msg)
                unapplied.append(msg)
            }
        }

        // Step 9: Fresh read-back & confirm against the imported preset
        // (NEVER querying bypassed effects; NEVER comparing optimistic local writes against themselves!).
        guard await stillLocked() else { return makeAbort("read-back", plan: plan) }
        try? await Task.sleep(for: settle)
        guard await stillLocked() else { return makeAbort("read-back", plan: plan) }

        if !writeFailures.isEmpty {
            let msg = "Some changes could not be sent to the pedal: \(writeFailures.joined(separator: ", "))."
            warnings.append(msg)
            unapplied.append(msg)
        }

        var freshFXReplies: [Slot: [Float]] = [:]
        var freshCabReply: CabSettings? = nil
        importFXCapture = { slot, floats in freshFXReplies[slot] = floats }
        importCabCapture = { settings in freshCabReply = settings }

        var mismatches: [PresetImportMismatch] = []
        var unverifiedReadbacks: [String] = []
        var readBackOk = false
        do {
            let readState = try await activeSession.stateFromNow()
            guard await stillLocked(), readState.presetIndex == sound.preset else {
                return makeAbort("read-back verification", plan: plan)
            }
            _ = await applyState(readState, presetLoad: false)
            guard await stillLocked() else { return makeAbort("read-back verification", plan: plan) }

            // Restore our live-written bypassed blocks so they stay marked loaded/known for re-export
            // without ever querying them on the pedal.
            for (slot, writtenBlock) in appliedBypassedBlocks {
                if readState.fx[slot.rawValue]?.on == false,
                   let idHex = writtenBlock.model?.idHex,
                   readState.fx[slot.rawValue]?.modelIdHex == idHex {
                    blocks[slot] = writtenBlock
                }
            }

            // Explicitly request FRESH read-back ONLY for active (on == true) known effects with parameters.
            // NEVER query an effect that is switched off!
            let activeSlots: [Slot] = Slot.allCases.filter { slot in
                guard readState.fx[slot.rawValue]?.on == true,
                      let b = blocks[slot],
                      b.on, b.unknownId == nil,
                      let m = b.model, !m.params.isEmpty else { return false }
                return true
            }
            if !activeSlots.isEmpty {
                freshFXReplies = [:]
                await activeSession.readFXParams(activeSlots, replacing: true, asked: live.edits.asked())
                let fxDeadline = Date().addingTimeInterval(3.0)
                while Date() < fxDeadline {
                    guard await stillLocked() else { break }
                    let reads = await activeSession.fxReads
                    if reads.pending == nil && reads.queued.isEmpty && !reads.draining { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
            guard await stillLocked() else { return makeAbort("FX read-back", plan: plan) }

            // Request a FRESH cab tone reply (type 95 -> 96) if cab is on from a slot.
            if readState.cabOn && !readState.cabFromLibrary && readState.cabSlot > 0 {
                freshCabReply = nil
                cab.known = []
                askForCab(again: 0)
                let cabDeadline = Date().addingTimeInterval(1.6)
                while freshCabReply == nil && Date() < cabDeadline {
                    guard await stillLocked() else { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
            guard await stillLocked() else { return makeAbort("cab read-back", plan: plan) }

            // Request a FRESH expression reply (type 60 -> 61) if expression was imported.
            var readExpr: ExpressionAssignments? = nil
            if plan.expression != nil {
                do {
                    let fresh = try await activeSession.readExpression(index: sound.preset)
                    guard await stillLocked() else { return makeAbort("expression read-back", plan: plan) }
                    expression = fresh
                    expressionPreset = sound.preset
                    readExpr = fresh
                } catch {
                    guard await stillLocked() else { return makeAbort("expression read-back", plan: plan) }
                    // Left nil so verification reports expression as unverified rather than passing silently.
                }
            }

            guard await stillLocked() else { return makeAbort("final verification", plan: plan) }

            let readback = PresetImportReadback(
                state: readState,
                cab: freshCabReply,
                activeFXWireFloats: freshFXReplies,
                tempo: presetTempo ?? readState.tempo,
                expression: readExpr
            )
            let verification = PresetImportVerification.verify(plan: plan, actual: readback, verifyCabMic: false)
            readBackOk = true
            mismatches = verification.mismatches
            unverifiedReadbacks = verification.unverifiedReadbacks
            for item in verification.unverified {
                warnings.append(item)
                unapplied.append(item)
            }
            for note in verification.notes {
                warnings.append(note)
            }
        } catch {
            guard await stillLocked() else { return makeAbort("read-back", plan: plan) }
            let msg = "Changes were sent, but the pedal could not be read back to confirm every setting."
            warnings.append(msg)
            unapplied.append(msg)
            unverifiedReadbacks.append(msg)
        }

        guard await stillLocked() else { return makeAbort("final verification", plan: plan) }

        let skippedSlots: [Slot] = Slot.allCases.filter { slot in
            switch plan.effects[slot] {
            case .skipNewer?: return true
            case .apply(_, _, let unread, _, _)?: return unread
            default: return false
            }
        }
        let missingCaptureResult: String? = {
            if case .missing = plan.capture { return plan.missingCapturePolicy == .bypass ? "off" : "kept" }
            return nil
        }()
        let missingCabResult: String? = {
            if case .missing = plan.cab { return plan.missingCabPolicy == .bypass ? "off" : "kept" }
            return nil
        }()

        // Total write failure: never report applied or mark the preset dirty when zero writes succeeded!
        if appliedSteps == 0 && !writeFailures.isEmpty {
            let summary = "Every preset write failed on the pedal (\(writeFailures.count) failed), so “\(plan.presetName)” was not applied."
            append("Import failed: \(summary)")
            toast(summary)
            return finish(PresetImportReport(
                status: .failed,
                presetName: plan.presetName,
                fileName: fileName,
                summary: summary,
                errors: [],
                warnings: warnings,
                unapplied: unapplied,
                mismatches: mismatches,
                readBackOk: readBackOk,
                appliedSteps: 0,
                failedSteps: writeFailures,
                unverifiedReadbacks: unverifiedReadbacks,
                skippedSlots: skippedSlots,
                missingCapture: missingCaptureResult,
                missingCab: missingCabResult
            ))
        }

        // Keep preset marked unsaved so the user explicitly chooses Save / Save as / Discard.
        if appliedSteps > 0 { dirty = true }

        let hasIssues = !warnings.isEmpty || !unapplied.isEmpty || !mismatches.isEmpty || !writeFailures.isEmpty || !readBackOk
        let status: PresetImportReport.Status = hasIssues ? .appliedWithWarnings : .applied
        let summary: String
        if !mismatches.isEmpty {
            summary = "Imported “\(plan.presetName)” as unsaved live edits with \(mismatches.count) mismatch\(mismatches.count == 1 ? "" : "es"). Review before saving or discarding."
        } else if !warnings.isEmpty || !unapplied.isEmpty {
            summary = "Imported “\(plan.presetName)” as unsaved live edits with notes to review. Choose Save, Save as, or Discard."
        } else {
            summary = "Imported “\(plan.presetName)” as unsaved live edits. Choose Save, Save as, or Discard."
        }

        append("Import finished: \(summary)")
        toast(summary)
        return finish(PresetImportReport(
            status: status,
            presetName: plan.presetName,
            fileName: fileName,
            summary: summary,
            errors: [],
            warnings: warnings,
            unapplied: unapplied,
            mismatches: mismatches,
            readBackOk: readBackOk,
            appliedSteps: appliedSteps,
            failedSteps: writeFailures,
            unverifiedReadbacks: unverifiedReadbacks,
            skippedSlots: skippedSlots,
            missingCapture: missingCaptureResult,
            missingCab: missingCabResult
        ))
    }
}

struct PresetExportError: Error, Equatable {
    let message: String
}
