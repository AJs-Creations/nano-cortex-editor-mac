// Single-preset JSON export and live-edit import (nano-preset 1.0-draft.1).
//
// Export builds a NanoCore `PresetExportSnapshot` (referencing captures only,
// keeping factory cab mic+position, never querying bypassed effects, never
// including serial/pedal name) and writes canonical JSON.
//
// Import validates strictly via `NanoPresetChecker` before touching the pedal,
// applies every part of the sound — including switched-off effects — under the
// preset-change lock, never queries bypassed effect values (crash risk on real
// hardware), never auto-saves, reads back to verify against the imported file,
// and keeps the preset marked unsaved for the user to Save / Save as / Discard.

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

    var hasDetails: Bool { !errors.isEmpty || !warnings.isEmpty || !unapplied.isEmpty || !mismatches.isEmpty }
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
        if importingPreset { return "A preset import is already running. Wait for it to finish." }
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
    func buildCurrentPresetExportData(exportedAt: Date = Date()) async -> Result<(data: Data, suggestedName: String), PresetExportError> {
        if let refusal = presetFileRefusal {
            return .failure(PresetExportError(message: refusal))
        }
        let sound = currentSound, conn = firstRead.number
        guard let activeSession = session, let st = state else {
            return .failure(PresetExportError(message: "Connect your Nano Cortex to export a preset."))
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

        // Optionally fetch capture details for the active slot so Cortex Cloud IDs / authors are preserved
        // as references only (never binary capture data).
        var capCloudId: String? = nil
        var capAuthor: String? = nil
        if latestState.captureOn, let capSlot = latestState.captureSlot {
            if let details = await fetchCaptureInfo(slot: capSlot), details.ok {
                capCloudId = details.cloudId
                if !details.author.isEmpty { capAuthor = details.author }
            }
            guard session === activeSession, firstRead.number == conn, stillOn(sound) else {
                return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export completed."))
            }
        }

        let name = currentExportPresetName()
        let currentState = state ?? latestState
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
        if let freshExp = try? await activeSession.readExpression(index: currentState.presetIndex) {
            guard session === activeSession, firstRead.number == conn, stillOn(sound) else {
                return .failure(PresetExportError(message: "The preset changed or the pedal disconnected before export completed."))
            }
            expression = freshExp
            expressionPreset = currentState.presetIndex
            exp = freshExp
        } else {
            exp = (expressionPreset == currentState.presetIndex) ? expression : nil
        }
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.1"

        let snapshot = PresetExportSnapshot(
            presetName: name,
            state: currentState,
            blocks: blocks,
            cab: cabSnap,
            tempo: presetTempo ?? currentState.tempo,
            expression: exp,
            library: lib,
            captureCloudId: capCloudId,
            captureAuthor: capAuthor,
            appVersion: appVersion,
            exportedAt: exportedAt
        )
        let data = PresetExporter.exportData(snapshot)
        return .success((data: data, suggestedName: PresetFileName.suggested(for: name)))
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
                append("Exported preset \(presetIndex + 1) to \(url.lastPathComponent)")
                toast("Exported \(url.lastPathComponent)")
                return nil
            } catch {
                let msg = "Could not write \(url.lastPathComponent): \(error.localizedDescription)"
                append("Export failed: \(msg)")
                toast(msg)
                return msg
            }
        }
    }

    // MARK: - Import (unsaved live edits only — NEVER auto-saves!)

    /// Imports a `nano-preset` JSON file as unsaved live edits onto the currently loaded preset.
    /// Never calls Save, Save as, or Rename. Aborts immediately if the preset changes or link drops.
    @discardableResult
    func importPreset(data: Data, fileName: String? = nil, showReportSheet: Bool = true) async -> PresetImportReport {
        func finish(_ report: PresetImportReport) -> PresetImportReport {
            lastImportReport = report
            if showReportSheet && (report.status != .applied || report.hasDetails) {
                presetImportReport = report
            }
            return report
        }

        if let refusal = presetFileRefusal {
            append("Import refused: \(refusal)")
            toast(refusal)
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: refusal,
                errors: [],
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        }

        // Step 1: Strict file/schema/meaning validation BEFORE sending a single byte to the pedal
        // (not even a library query or audition stop).
        let precheck = NanoPresetChecker.shared.check(data)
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

        // Stop any running audition first, then re-check guards and capture preset-change lock.
        if let auditionStop = await auditionRefusal("Preset import") {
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
        if let refusal = presetFileRefusal {
            toast(refusal)
            return finish(PresetImportReport(
                status: .failed,
                presetName: fileName ?? "Preset",
                fileName: fileName,
                summary: refusal,
                errors: [],
                warnings: [],
                unapplied: [],
                mismatches: []
            ))
        }

        let sound = currentSound
        let conn = firstRead.number
        guard let activeSession = session else {
            let msg = "Connect your Nano Cortex to import a preset."
            toast(msg)
            return finish(PresetImportReport(status: .failed, presetName: fileName ?? "Preset", fileName: fileName, summary: msg, errors: [], warnings: [], unapplied: [], mismatches: []))
        }

        func stillLocked() -> Bool {
            session === activeSession && connected && firstRead.number == conn && stillOn(sound)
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

        // Fetch library before planning so capture hashes/names and factory cabs resolve accurately.
        let lib = await ensureLibrary()
        guard stillLocked() else { return makeAbort("reading library", plan: nil) }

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
        switch PresetImportPlanner.plan(data: data, environment: env) {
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

        importingPreset = true
        defer { importingPreset = false }

        // Cancel any delayed post-enable FX reads so nothing fires behind our back.
        enableReads.values.forEach { $0.cancel() }
        enableReads = [:]

        var warnings = plan.warnings
        var unapplied = plan.unapplied
        var writeFailures: [String] = []
        let settle = Duration.milliseconds(importSettleMs)

        func sendStep(_ label: String, _ op: () async -> Bool) async -> Bool {
            let ok = await op()
            if !ok { writeFailures.append(label) }
            return ok
        }

        append("Importing “\(plan.presetName)” as unsaved live edits onto preset \(sound.preset + 1)…")

        // Step 2: Amp knobs (all 5)
        for knob in AmpKnob.allCases {
            guard stillLocked() else { return makeAbort("amp \(knob.rawValue)", plan: plan) }
            if let raw = plan.ampRaw[knob] {
                amp[knob] = raw
                _ = await sendStep("Amp \(knob.rawValue)") { await activeSession.setAmp(knob, raw) }
            }
        }

        // Step 3: Capture volume + slot/bypass
        guard stillLocked() else { return makeAbort("capture volume", plan: plan) }
        captureVolumeDb = Capture.rawToDb(plan.captureVolumeRaw)
        _ = await sendStep("Capture volume") { await activeSession.setCaptureVolume(raw: plan.captureVolumeRaw) }

        guard stillLocked() else { return makeAbort("capture", plan: plan) }
        switch plan.capture {
        case .bypass:
            captureOn = false
            _ = await sendStep("Capture bypass") { await activeSession.bypassCapture() }
        case .selectSlot(let slot, let name):
            captureOn = true; captureSlot = slot; captureFromLibrary = false; captureName = name
            _ = await sendStep("Capture slot \(slot)") { await activeSession.selectCapture(slot: slot) }
        case .missing:
            break
        }

        // Step 4: Gate on/off + reduction raw (supports values outside 108–208 too)
        guard stillLocked() else { return makeAbort("gate", plan: plan) }
        gateOn = plan.gateOn
        _ = await sendStep("Gate on/off") { await activeSession.setGate(on: plan.gateOn) }
        guard stillLocked() else { return makeAbort("gate reduction", plan: plan) }
        gate = GateReduction(raw: plan.gateReductionRaw)
        _ = await sendStep("Gate reduction") { await activeSession.setGateReduction(raw: plan.gateReductionRaw) }

        // Step 5: Cab slot/bypass + mic/position + tone
        guard stillLocked() else { return makeAbort("cab", plan: plan) }
        switch plan.cab {
        case .bypass:
            cab.on = false; cab.slot = 0; cab.fromLibrary = false; cab.known = []
            _ = await sendStep("Cab bypass") { await activeSession.selectCab(slot: 0) }
        case .selectSlot(let slot, let name, let mic, let position, let isFactory):
            cab.on = true; cab.slot = slot; cab.fromLibrary = false; cab.name = name; cab.known = []
            _ = await sendStep("Cab slot \(slot)") { await activeSession.selectCab(slot: slot) }
            try? await Task.sleep(for: settle)
            guard stillLocked() else { return makeAbort("cab settings", plan: plan) }

            if isFactory, (mic != nil || position != nil) {
                let targetMic = mic ?? cab.mic
                let targetPos = position ?? cab.position
                let libIndex = lib?.factoryIRs.first(where: { $0.name == name })?.index ?? cab.libraryIndex
                if let libIndex {
                    cab.mic = targetMic; cab.position = targetPos; cab.libraryIndex = libIndex
                    _ = await sendStep("Cab mic/position") {
                        await activeSession.setCabMic(libraryIndex: libIndex, cabName: name, mic: targetMic, position: targetPos)
                    }
                } else {
                    let msg = "Could not apply cab microphone/position for “\(name)” because its factory library index is unknown."
                    warnings.append(msg)
                    unapplied.append(msg)
                }
            }

            guard stillLocked() else { return makeAbort("cab tone", plan: plan) }
            cab.levelDb = Cab.levelNormalizedToDb(Double(plan.cabLevelNorm)); cab.known.insert(.level)
            _ = await sendStep("Cab level") { await activeSession.setCabLevel(normalized: plan.cabLevelNorm) }
            guard stillLocked() else { return makeAbort("cab high pass", plan: plan) }
            cab.highPassHz = Cab.normalizedToHighPass(Double(plan.cabHighPassNorm)); cab.known.insert(.highPass)
            _ = await sendStep("Cab high pass") { await activeSession.setCabHighPass(normalized: plan.cabHighPassNorm) }
            guard stillLocked() else { return makeAbort("cab low pass", plan: plan) }
            cab.lowPassHz = Cab.normalizedToLowPass(Double(plan.cabLowPassNorm)); cab.known.insert(.lowPass)
            _ = await sendStep("Cab low pass") { await activeSession.setCabLowPass(normalized: plan.cabLowPassNorm) }
        case .missing:
            break
        }

        // Step 6: Effects (all 5 slots, INCLUDING switched-off effects; NEVER query bypassed effects!)
        var appliedBypassedBlocks: [Slot: Block] = [:]
        for slot in Slot.allCases {
            guard stillLocked() else { return makeAbort(slot.title, plan: plan) }
            guard let action = plan.effects[slot] else { continue }
            switch action {
            case .empty:
                var b = blocks[slot] ?? Block(model: nil, on: false)
                b.model = nil; b.unknownId = nil; b.on = false; b.reset(preset: nil)
                blocks[slot] = b
                _ = await sendStep("\(slot.title) off") { await activeSession.setFX(slot, on: false) }
            case .skipNewer:
                break
            case .apply(let model, let on, let unread, let wireFloats, let uiValues):
                // If target is OFF and currently ON, switch OFF first so no 137 read can ever fire for it.
                if !on, blocks[slot]?.on == true {
                    _ = await sendStep("\(slot.title) off") { await activeSession.setFX(slot, on: false) }
                    guard stillLocked() else { return makeAbort(slot.title, plan: plan) }
                }

                // Always select model so we never assume an "Empty" or existing preset has the same model/defaults.
                let modelChanged = blocks[slot]?.model?.id != model.id || blocks[slot]?.unknownId != nil
                if modelChanged {
                    _ = await sendStep("\(slot.title) model \(model.name)") { await activeSession.setFXModel(slot, model) }
                    try? await Task.sleep(for: settle)
                    guard stillLocked() else { return makeAbort("\(slot.title) parameters", plan: plan) }
                }

                // Write every parameter in wire order (even when `on == false`!).
                let sortedParams = model.params.sorted { $0.wireIndex < $1.wireIndex }
                for p in sortedParams {
                    guard stillLocked() else { return makeAbort("\(slot.title) \(p.name)", plan: plan) }
                    let norm: Float = p.wireIndex < wireFloats.count
                        ? wireFloats[p.wireIndex]
                        : FXParams.normalized(p.defaultValue, meta: p.meta)
                    _ = await sendStep("\(slot.title) \(p.name)") {
                        await activeSession.setFXParam(slot, index: p.wireIndex, normalized: norm)
                    }
                }

                // Apply final on/off state.
                guard stillLocked() else { return makeAbort("\(slot.title) on/off", plan: plan) }
                _ = await sendStep("\(slot.title) \(on ? "on" : "off")") { await activeSession.setFX(slot, on: on) }

                var b = Block(model: model, on: on, values: uiValues, unknownId: nil, preset: sound.preset)
                b.loaded = !unread
                b.fromSaved = false
                b.preset = sound.preset
                blocks[slot] = b
                if !on { appliedBypassedBlocks[slot] = b }
            }
        }

        // Step 7: Tempo
        if plan.applyTempo {
            guard stillLocked() else { return makeAbort("tempo", plan: plan) }
            if tempo23 {
                setTempo(plan.tempoBpm, live: false)
                await flushTempo()
            } else {
                presetTempo = plan.tempoBpm
                pedalPlays(plan.tempoBpm)
                _ = await sendStep("Tempo") { await activeSession.setTempo(bpm: plan.tempoBpm, live: false) }
            }
        }

        // Step 8: Expression assignments (only when present in JSON)
        if let exp = plan.expression {
            guard stillLocked() else { return makeAbort("expression assignments", plan: plan) }
            do {
                let ok = try await activeSession.saveExpression(index: sound.preset, exp)
                if ok {
                    expression = exp
                    expressionPreset = sound.preset
                } else {
                    let msg = "The pedal refused the expression pedal assignments."
                    warnings.append(msg)
                    unapplied.append(msg)
                }
            } catch {
                let msg = "Expression pedal assignments could not be written."
                warnings.append(msg)
                unapplied.append(msg)
            }
        }

        // Step 9: Read back & confirm against the imported preset (NEVER querying bypassed effects!).
        guard stillLocked() else { return makeAbort("read-back", plan: plan) }
        try? await Task.sleep(for: settle)
        guard stillLocked() else { return makeAbort("read-back", plan: plan) }

        if !writeFailures.isEmpty {
            let msg = "Some changes could not be sent to the pedal: \(writeFailures.joined(separator: ", "))."
            warnings.append(msg)
            unapplied.append(msg)
        }

        var mismatches: [PresetImportMismatch] = []
        do {
            let readState = try await activeSession.stateFromNow()
            guard stillLocked(), readState.presetIndex == sound.preset else {
                return makeAbort("read-back verification", plan: plan)
            }
            _ = await applyState(readState, presetLoad: false)

            // Restore our live-written bypassed blocks so they stay marked loaded/known for re-export
            // without ever querying them on the pedal.
            for (slot, writtenBlock) in appliedBypassedBlocks {
                if readState.fx[slot.rawValue]?.on == false,
                   let idHex = writtenBlock.model?.idHex,
                   readState.fx[slot.rawValue]?.modelIdHex == idHex {
                    blocks[slot] = writtenBlock
                }
            }

            // Explicitly read ONLY active (on == true) known effects that have parameters.
            // NEVER query an effect that is switched off!
            let activeSlots: [Slot] = Slot.allCases.filter { slot in
                guard readState.fx[slot.rawValue]?.on == true,
                      let b = blocks[slot],
                      b.on, b.unknownId == nil,
                      let m = b.model, !m.params.isEmpty else { return false }
                return true
            }
            if !activeSlots.isEmpty {
                await activeSession.readFXParams(activeSlots, replacing: true, asked: live.edits.asked())
                let fxDeadline = Date().addingTimeInterval(3.0)
                while Date() < fxDeadline && stillLocked() {
                    let reads = await activeSession.fxReads
                    if reads.pending == nil && reads.queued.isEmpty && !reads.draining { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }

            // Refresh cab tone if cab is on from a slot.
            if readState.cabOn && !readState.cabFromLibrary && readState.cabSlot > 0 {
                cab.known = []
                askForCab()
                let cabDeadline = Date().addingTimeInterval(1.5)
                while !cab.loaded && Date() < cabDeadline && stillLocked() {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }

            guard stillLocked() else { return makeAbort("read-back verification", plan: plan) }

            var readExpr: ExpressionAssignments? = nil
            if plan.expression != nil {
                readExpr = try? await activeSession.readExpression(index: sound.preset)
                if let readExpr, stillLocked() {
                    expression = readExpr
                    expressionPreset = sound.preset
                }
            }

            var activeWire: [Slot: [Float]] = [:]
            for slot in activeSlots {
                if let b = blocks[slot], b.valuesKnown(preset: sound.preset), let floats = b.model?.wireFloats(b.values) {
                    activeWire[slot] = floats
                }
            }

            let readCab: CabSettings? = (cab.on && !cab.fromLibrary && cab.slot > 0 && cab.loaded)
                ? CabSettings(
                    libraryIndex: cab.libraryIndex,
                    name: cab.name,
                    mic: cab.mic,
                    position: cab.position,
                    positionFromRecord: cabPositionFromRecord,
                    levelDb: cab.levelDb,
                    highPassHz: cab.highPassHz,
                    lowPassHz: cab.lowPassHz
                )
                : nil

            let readback = PresetImportReadback(
                state: readState,
                cab: readCab,
                activeFXWireFloats: activeWire,
                tempo: presetTempo ?? readState.tempo,
                expression: readExpr
            )
            mismatches = PresetImportVerification.compare(plan: plan, actual: readback)
        } catch {
            guard stillLocked() else { return makeAbort("read-back", plan: plan) }
            let msg = "Changes were sent, but the pedal could not be read back to confirm every setting."
            warnings.append(msg)
        }

        // Keep preset marked unsaved so the user explicitly chooses Save / Save as / Discard.
        dirty = true

        let hasIssues = !warnings.isEmpty || !unapplied.isEmpty || !mismatches.isEmpty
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
            mismatches: mismatches
        ))
    }
}

struct PresetExportError: Error, Equatable {
    let message: String
}
